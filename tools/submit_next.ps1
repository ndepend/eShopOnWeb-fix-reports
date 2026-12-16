# eShopOnWeb PR queue: submits the next NDepend pull request to NimblePros/eShopOnWeb when the previous one is merged.
# Launched by eShopOnWeb-next-PR.cmd (desktop shortcut). Windows PowerShell 5.1 compatible.
#
# One open PR at a time (NimblePros limit for contributors without write access). Each queued entry of queue/queue.json is
# ONE reviewed commit on a branch of the ndepend fork; it is cherry-picked on the current upstream main, checked locally
# (build + tests of the test projects it touches + dotnet format), pushed, and opened as a PR with queue/<id>.md.
# Never: merges, comments, edits a PR, opens a second PR.
#
# -WhatIf        : does everything locally (fetch, cherry-pick, build, tests) but pushes nothing and opens nothing
# -AssumeMerged  : (testing) treats the open PR as merged
param([string]$Root = (Join-Path $env:USERPROFILE 'eShopOnWebQueue'), [switch]$WhatIf, [switch]$AssumeMerged)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$Upstream = 'NimblePros/eShopOnWeb'
$ForkOwner = 'ndepend'
$Reports = Split-Path -Parent $PSScriptRoot                 # this script lives in <reports repo>\tools
$QueueFile = Join-Path $Reports 'queue\queue.json'
$IndexFile = Join-Path $Reports 'index.html'
$Clone = Join-Path $Root 'eShopOnWeb'
$Utf8 = New-Object System.Text.UTF8Encoding $false

function Write-Step([string]$msg, [string]$color = 'Gray') { Write-Host ("[{0:HH:mm:ss}] {1}" -f (Get-Date), $msg) -ForegroundColor $color }
function Invoke-Git {
   param([string]$Dir, [Parameter(ValueFromRemainingArguments = $true)][string[]]$GitArgs)
   $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
   $out = & git -C $Dir @GitArgs 2>&1 | ForEach-Object { "$_" }
   $code = $LASTEXITCODE; $ErrorActionPreference = $eap
   if ($code -ne 0) { throw "git $($GitArgs -join ' ') failed (exit $code):`n$($out -join "`n")" }
   return $out
}
function Ask-YesNo([string]$question) { $a = Read-Host "$question [y/N]"; return ($a -match '^[yY]') }

# ---- GitHub API with the git credential of github.com (Git Credential Manager: a browser login the first time)
$script:Token = $null
function Get-Token {
   if ($script:Token) { return $script:Token }
   # stdin as raw bytes: Windows PowerShell 5.1 pipes (and its StreamWriter writes) a BOM that git rejects ("missing protocol field")
   $psi = New-Object System.Diagnostics.ProcessStartInfo 'git', 'credential fill'
   $psi.UseShellExecute = $false; $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true
   $oldEnc = [Console]::InputEncoding
   [Console]::InputEncoding = New-Object System.Text.UTF8Encoding $false   # .NET Framework writes this encoding's BOM at Start
   try { $proc = [System.Diagnostics.Process]::Start($psi) } finally { [Console]::InputEncoding = $oldEnc }
   $bytes = [Text.Encoding]::ASCII.GetBytes("protocol=https`nhost=github.com`n`n")   # raw bytes: a StreamWriter may emit a BOM
   $proc.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length); $proc.StandardInput.Close()
   $lines = $proc.StandardOutput.ReadToEnd() -split "`n"
   $proc.WaitForExit()
   foreach ($l in $lines) { if ($l -like 'password=*') { $script:Token = $l.Substring(9).Trim() } }
   if (-not $script:Token) { throw 'No GitHub credential: run "git credential-manager github login" (or push once from this machine) and retry.' }
   return $script:Token
}
function Invoke-GitHub([string]$method, [string]$path, $body = $null) {
   $headers = @{ Authorization = "Bearer $(Get-Token)"; Accept = 'application/vnd.github+json'; 'User-Agent' = 'eshop-pr-queue'; 'X-GitHub-Api-Version' = '2022-11-28' }
   $uri = "https://api.github.com$path"
   if ($body -ne $null) {
      $json = $body | ConvertTo-Json -Depth 5
      $r = Invoke-RestMethod -Method $method -Uri $uri -Headers $headers -Body ([Text.Encoding]::UTF8.GetBytes($json)) -ContentType 'application/json; charset=utf-8'
      return $r
   }
   # Windows PowerShell 5.1 hands a JSON list over as ONE object: through a variable, 'return' gives its items one by one,
   # so the callers' Where-Object and foreach see each pull request, review or comment
   $r = Invoke-RestMethod -Method $method -Uri $uri -Headers $headers
   return $r
}

# ---- queue + index.html
function Save-Queue($queue) { if ($WhatIf) { return }; [IO.File]::WriteAllText($QueueFile, ($queue | ConvertTo-Json -Depth 6), $Utf8) }
function Issue-Links($issues) {
   $links = @($issues | ForEach-Object { "<a href=`"https://github.com/$Upstream/issues/$_`">#$_</a>" })
   return ($links -join ' and ')
}
function Set-IndexStatus($entry, [string]$state) {
   if ($WhatIf -or -not (Test-Path $IndexFile)) { return }
   $html = [IO.File]::ReadAllText($IndexFile, $Utf8)
   $cell = "<a href=`"https://github.com/$Upstream/pull/$($entry.pr)`">#$($entry.pr)</a> ($state, part of $(Issue-Links $entry.issues))"
   $rx = New-Object System.Text.RegularExpressions.Regex ('(<td>' + [regex]::Escape($entry.id) + '</td>(?:<td>.*?</td>){2}<td>)(.*?)(</td>)')
   if (-not $rx.IsMatch($html)) { Write-Step "index.html: no row for $($entry.id), status not shown there" Yellow; return }
   $html = $rx.Replace($html, { param($m) $m.Groups[1].Value + $cell + $m.Groups[3].Value }, 1)
   if ($entry.oldCommit -and $entry.commit -and $entry.oldCommit -ne $entry.commit) {
      $html = $html.Replace("commit/$($entry.oldCommit)`">commit $($entry.oldCommit.Substring(0, 7))", "commit/$($entry.commit)`">commit $($entry.commit.Substring(0, 7))")
   }
   [IO.File]::WriteAllText($IndexFile, $html, $Utf8)
}
function Publish-Reports([string]$message) {
   if ($WhatIf) { Write-Step "WhatIf: not pushing the reports repo ($message)" Yellow; return }
   Invoke-Git $Reports add -A | Out-Null
   $staged = Invoke-Git $Reports diff --cached --name-only
   if (-not $staged) { return }
   # A machine with no git identity (a fresh laptop) cannot commit: commit as the author of this repo's previous commit
   $hadIdentity = [bool](& git -C $Reports config user.email)
   if (-not $hadIdentity) {
      $who = "$(& git -C $Reports log -1 '--format=%an|%ae')".Split('|')
      $env:GIT_AUTHOR_NAME = $who[0]; $env:GIT_AUTHOR_EMAIL = $who[1]
      $savedCommitter = @($env:GIT_COMMITTER_NAME, $env:GIT_COMMITTER_EMAIL)
      $env:GIT_COMMITTER_NAME = $who[0]; $env:GIT_COMMITTER_EMAIL = $who[1]
   }
   try { Invoke-Git $Reports commit -q -m $message | Out-Null }
   finally {
      if (-not $hadIdentity) {
         $env:GIT_AUTHOR_NAME = $null; $env:GIT_AUTHOR_EMAIL = $null
         $env:GIT_COMMITTER_NAME = $savedCommitter[0]; $env:GIT_COMMITTER_EMAIL = $savedCommitter[1]
      }
   }
   Invoke-Git $Reports push -q | Out-Null
   Write-Step "reports site updated: $message" Green
}

# ---- main
Write-Host ''
Write-Step 'eShopOnWeb PR queue' Cyan
$me = (Invoke-GitHub GET '/user').login
if ($me -ne $ForkOwner) { Write-Step "This machine's GitHub login is '$me', not '$ForkOwner': run 'git credential-manager github login' and sign in as $ForkOwner." Red; exit 1 }
Write-Step "signed in to GitHub as $me"
$queue = Get-Content $QueueFile -Raw -Encoding UTF8 | ConvertFrom-Json
$entries = @($queue.entries)

# 1. The PR in flight
$open = @($entries | Where-Object { $_.status -eq 'open' })
foreach ($e in $open) {
   $pr = Invoke-GitHub GET "/repos/$Upstream/pulls/$($e.pr)"
   if ($pr.merged_at -or $AssumeMerged) {
      Write-Step "$($e.id) #$($e.pr) merged$(if ($AssumeMerged) { ' (ASSUMED, test mode)' })" Green
      if (-not $AssumeMerged) {
         $e.status = 'merged'; $e | Add-Member -Force NoteProperty mergedAt $pr.merged_at
         Set-IndexStatus $e 'merged'; Save-Queue $queue; Publish-Reports "queue: $($e.id) #$($e.pr) merged"
      }
      continue
   }
   if ($pr.state -eq 'closed') {
      $e.status = 'closed-unmerged'; Save-Queue $queue; Set-IndexStatus $e 'closed'; Publish-Reports "queue: $($e.id) #$($e.pr) closed without merge"
      Write-Step "$($e.id) #$($e.pr) was CLOSED WITHOUT MERGE. The queue stops here: read the PR, then ask Claude what to do." Red
      exit 1
   }
   $days = [int]((Get-Date) - [datetime]$pr.created_at).TotalDays
   Write-Step "$($e.id) #$($e.pr) is still open ($days days): https://github.com/$Upstream/pull/$($e.pr)" Yellow
   $reviews = @(Invoke-GitHub GET "/repos/$Upstream/pulls/$($e.pr)/reviews" | Where-Object { $_.state -eq 'CHANGES_REQUESTED' })
   $comments = @(Invoke-GitHub GET "/repos/$Upstream/issues/$($e.pr)/comments" | Where-Object { $_.user.type -ne 'Bot' -and $_.user.login -ne $ForkOwner })
   foreach ($c in @($reviews) + @($comments)) {
      $text = "$($c.body)"; if ($text.Length -gt 400) { $text = $text.Substring(0, 400) + ' ...' }
      Write-Step "  comment by $($c.user.login): $text" Magenta
   }
   if ($reviews.Count -gt 0 -or $comments.Count -gt 0) { Write-Step 'The maintainer wrote on it: nothing to submit until it is handled.' Magenta }
   else { Write-Step 'Nothing to do: come back after the merge.' }
   exit 0
}

# 2. Another open PR by ndepend (opened by hand?) blocks the queue
$others = @(Invoke-GitHub GET "/repos/$Upstream/pulls?state=open&per_page=100" | Where-Object { $_.user.login -eq $ForkOwner })
if ($others.Count -gt 0 -and -not $AssumeMerged) { Write-Step "Another ndepend PR is open: #$($others[0].number) $($others[0].title). Nothing submitted." Yellow; exit 0 }

# 3. The next queued entry
$next = $entries | Where-Object { $_.status -eq 'queued' } | Select-Object -First 1
if (-not $next) {
   $waiting = @($entries | Where-Object { $_.status -eq 'not-ready' })
   if ($waiting.Count -gt 0) { Write-Step "No reviewed PR left to submit ($($waiting.Count) not ready yet)." Yellow } else { Write-Step 'Queue done: every PR was submitted.' Green }
   exit 0
}
Write-Step "Next: $($next.id) on branch $($next.branch)" Cyan

# 4. Local clone of the fork, the commit cherry-picked on the current upstream main
if (-not (Test-Path (Join-Path $Clone '.git'))) {
   Write-Step "cloning https://github.com/$ForkOwner/eShopOnWeb.git into $Clone (first run)"
   New-Item -ItemType Directory -Force $Root | Out-Null
   Invoke-Git $Root clone -q "https://github.com/$ForkOwner/eShopOnWeb.git" $Clone | Out-Null
}
$remotes = Invoke-Git $Clone remote
if ($remotes -notcontains 'upstream') { Invoke-Git $Clone remote add upstream "https://github.com/$Upstream.git" | Out-Null }
Write-Step 'fetching upstream main and the queued branch'
Invoke-Git $Clone fetch -q upstream main | Out-Null
# "+": a queued branch may have been force-pushed since this clone last saw it (a refreshed commit message): without it git refuses the update
Invoke-Git $Clone fetch -q origin "+$($next.branch):refs/remotes/origin/$($next.branch)" | Out-Null
try { Invoke-Git $Clone cherry-pick --abort | Out-Null } catch { }   # a leftover from an interrupted launch
Invoke-Git $Clone reset -q --hard | Out-Null
Invoke-Git $Clone clean -q -fd | Out-Null
Invoke-Git $Clone switch -q -C $next.branch upstream/main | Out-Null
$author = Invoke-Git $Clone log -1 '--format=%an|%ae' $next.commit
$env:GIT_COMMITTER_NAME = $author.Split('|')[0]; $env:GIT_COMMITTER_EMAIL = $author.Split('|')[1]
try { Invoke-Git $Clone cherry-pick $next.commit | Out-Null }
catch {
   Invoke-Git $Clone cherry-pick --abort | Out-Null
   Write-Step "$($next.id) CONFLICTS with the current main: it needs a manual rebase (ask Claude after the holidays)." Red
   $next.status = 'conflict'; Save-Queue $queue; Publish-Reports "queue: $($next.id) conflicts with main, skipped"
   Write-Step 'Marked "conflict". Launch the shortcut again to submit the next one (it may need this one: the build check will tell).' Yellow
   exit 1
}
$newSha = (Invoke-Git $Clone rev-parse HEAD) | Select-Object -First 1
$files = @(Invoke-Git $Clone diff --name-only upstream/main HEAD)
Write-Step "cherry-picked: $($files.Count) files, commit $($newSha.Substring(0, 7))"

# 5. Local check: build + tests of each touched test project (all unit tests when src/ changes), dotnet format
$hasDotnet = $true
try { & dotnet --version | Out-Null } catch { $hasDotnet = $false }
if (-not $hasDotnet) {
   if (-not (Ask-YesNo 'dotnet (SDK 11) is not installed here: submit WITHOUT the local build and test check (the upstream CI will run them)?')) { exit 1 }
}
else {
   $projects = @($files | Where-Object { $_ -like 'tests/*' } | ForEach-Object { $_.Split('/')[1] } | Sort-Object -Unique)
   if (@($files | Where-Object { $_ -like 'src/*' -or $_ -like '*.props' }).Count -gt 0 -and $projects -notcontains 'UnitTests') { $projects += 'UnitTests' }
   $failed = $false
   foreach ($p in $projects) {
      $proj = "tests/$p/$p.csproj"
      if (-not (Test-Path (Join-Path $Clone $proj))) { continue }
      Write-Step "build + test $p"
      Push-Location $Clone
      try {
         $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
         $b = & dotnet build $proj -c Debug -v q -nologo 2>&1 | ForEach-Object { "$_" }
         if ($LASTEXITCODE -ne 0) { $failed = $true; $b | Select-String ' error ' | Select-Object -First 10 | ForEach-Object { Write-Step $_.Line.Trim() Red } }
         else {
            $t = & dotnet test --no-build --project $proj 2>&1 | ForEach-Object { "$_" }
            $sum = $t | Select-String -Pattern '^\s*(total|failed|succeeded):' | ForEach-Object { $_.Line.Trim() }
            Write-Step "  $($sum -join '  ')"
            # IntegrationTests needs Docker (SQL Server containers): its red tests are expected here
            if ($LASTEXITCODE -ne 0 -and $p -ne 'IntegrationTests') { $failed = $true; $t | Select-String 'failed ' | Select-Object -First 10 | ForEach-Object { Write-Step $_.Line.Trim() Red } }
         }
         $cs = @($files | Where-Object { $_ -like '*.cs' -and $_ -like "tests/$p/*" })
         if ($cs.Count -gt 0) {
            & dotnet format $proj --verify-no-changes --include $cs 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) { $failed = $true; Write-Step "  dotnet format: the files of $p are not formatted" Red }
         }
         $ErrorActionPreference = $eap
      }
      finally { Pop-Location }
   }
   if ($failed) {
      $next.status = 'check-failed'; Save-Queue $queue; Publish-Reports "queue: $($next.id) red on the current main, skipped"
      Write-Step "$($next.id) is RED on the current main: not submitted, marked check-failed. Launch again to try the next one." Red
      exit 1
   }
   Write-Step 'local check green' Green
}

# 6. Push + open the PR
$note = [IO.File]::ReadAllText((Join-Path $Reports "queue\$($next.id).md"), $Utf8) -replace "`r`n", "`n"
if ($note -notmatch '(?s)^Title:\n(.+?)\n\nBody:\n(.+)$') { throw "queue\$($next.id).md: expected 'Title:' then 'Body:'" }
$title = $Matches[1].Trim(); $body = $Matches[2].Trim()
if ($WhatIf) {
   Write-Step "WhatIf: would push $($next.branch) ($($newSha.Substring(0, 7))) and open:" Yellow
   Write-Host "  $title" -ForegroundColor White
   exit 0
}
Write-Step "pushing $($next.branch)"
Invoke-Git $Clone push -q --force-with-lease "origin" "$($next.branch):$($next.branch)" | Out-Null
$existing = @(Invoke-GitHub GET "/repos/$Upstream/pulls?state=all&head=$($ForkOwner):$($next.branch)")
if ($existing.Count -gt 0 -and $existing[0].state -eq 'open') { $num = $existing[0].number; Write-Step "PR already open: #$num" Yellow }
else {
   $created = Invoke-GitHub POST "/repos/$Upstream/pulls" @{ title = $title; head = "$($ForkOwner):$($next.branch)"; base = 'main'; body = $body; maintainer_can_modify = $true }
   $num = $created.number
}
Write-Step "OPENED #$num  $title" Green
Write-Step "https://github.com/$Upstream/pull/$num" Green
$next | Add-Member -Force NoteProperty oldCommit $next.commit
$next.commit = $newSha; $next.status = 'open'
$next | Add-Member -Force NoteProperty pr $num
$next | Add-Member -Force NoteProperty openedAt (Get-Date).ToString('yyyy-MM-dd')
Set-IndexStatus $next 'open'
$next.PSObject.Properties.Remove('oldCommit')
Save-Queue $queue
Publish-Reports "queue: $($next.id) opened as #$num"
