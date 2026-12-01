<#
floaterm-relay.ps1: the Windows end of Floaterm's remote-hosts mailbox. No Floaterm needed here.

Usage:
  powershell -NoProfile -File floaterm-relay.ps1 follow <role> [-FromStart]
      Print inbox lines addressed to <role> as they arrive (one JSON line each; runs until stopped).
      -FromStart also prints the lines already in the inbox.
  powershell -NoProfile -File floaterm-relay.ps1 reply <role> [message ...]
      Append a reply to the outbox. With no message, or "-", the message is read from stdin.
  powershell -NoProfile -File floaterm-relay.ps1 init
      Create the relay directory and both files.

Environment:
  FLOATERM_RELAY_DIR   relay directory (default: ~\.floaterm-relay; match relayDir in the Mac's hosts.json)
  FLOATERM_RELAY_TO    who replies are addressed to (default: controller)

Files, one JSON object per line (UTF-8, no BOM):
  inbox.jsonl   {"ts","to","from","msg"[,"todo"]}  appended by the controller's Mac over ssh stdin
  outbox.jsonl  {"ts","to","from","msg"}           appended here; the Mac reads new lines (remote_replies)

With Claude Code on this machine, watch the inbox with the Monitor tool:
  Monitor: powershell -NoProfile -File floaterm-relay.ps1 follow voice
and report back with a reply. A line "done: <role> ... todo <id8>" marks that to-do done on the Mac
(the Korean form is in docs/floaterm/REMOTE.md). This file is ASCII so Windows PowerShell 5.1 reads it as is.

Nothing here evaluates message text; the Mac treats outbox lines as data, never as commands.
#>
param(
    [Parameter(Position = 0)][string]$Command,
    [Parameter(Position = 1)][string]$Role,
    [Parameter(Position = 2, ValueFromRemainingArguments = $true)][string[]]$Message,
    [switch]$FromStart
)

$ErrorActionPreference = 'Stop'
$Dir = if ($env:FLOATERM_RELAY_DIR) { $env:FLOATERM_RELAY_DIR } else { Join-Path $HOME '.floaterm-relay' }
$Inbox = Join-Path $Dir 'inbox.jsonl'
$Outbox = Join-Path $Dir 'outbox.jsonl'
$Utf8 = New-Object System.Text.UTF8Encoding($false)

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath -TotalCount 15 | Select-Object -Skip 1 | ForEach-Object { [Console]::Error.WriteLine($_) }
    exit 2
}

# Same charset Floaterm accepts: letters, digits, . _ - (first one a letter or digit), at most 40.
function Assert-Role([string]$Name) {
    if (-not ($Name -cmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$')) {
        [Console]::Error.WriteLine('floaterm-relay: invalid role: use letters, digits, . _ - (40 max)')
        exit 2
    }
}

function Initialize-Relay {
    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    foreach ($file in @($Inbox, $Outbox)) {
        if (-not (Test-Path -LiteralPath $file)) { [IO.File]::WriteAllText($file, '', $Utf8) }
    }
}

switch ($Command) {
    'init' { Initialize-Relay }
    'follow' {
        Assert-Role $Role
        Initialize-Relay
        [Console]::OutputEncoding = $Utf8
        $from = if ($FromStart) { @{} } else { @{ Tail = 0 } }
        Get-Content -LiteralPath $Inbox -Encoding UTF8 -Wait @from | ForEach-Object {
            $line = $_
            try { $object = $line | ConvertFrom-Json } catch { return }
            if ($object.to -ceq $Role) { [Console]::Out.WriteLine($line); [Console]::Out.Flush() }
        }
    }
    'reply' {
        Assert-Role $Role
        $to = if ($env:FLOATERM_RELAY_TO) { $env:FLOATERM_RELAY_TO } else { 'controller' }
        Assert-Role $to
        if ($Message -and -not ($Message.Count -eq 1 -and $Message[0] -eq '-')) {
            $text = $Message -join ' '
        } else {
            [Console]::InputEncoding = $Utf8
            $text = [Console]::In.ReadToEnd().TrimEnd("`r", "`n")
        }
        if (-not $text) {
            [Console]::Error.WriteLine('floaterm-relay: empty message')
            exit 2
        }
        Initialize-Relay
        $record = [ordered]@{
            ts   = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
            to   = $to
            from = $Role
            msg  = $text
        }
        $json = $record | ConvertTo-Json -Compress
        [IO.File]::AppendAllText($Outbox, $json + "`n", $Utf8)
    }
    default { Show-Usage }
}
