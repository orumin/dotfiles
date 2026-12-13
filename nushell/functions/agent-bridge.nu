#!/usr/bin/env nu
# On-demand bridges from Windows gpg-agent to SSH clients/remotes.
# The bridge itself is powershell/agent-bridge.ps1.

const module_dir = path self .
const default_port = 47101

def assert-windows [] {
  if $nu.os-info.name != "windows" {
    error make { msg: "agent-bridge is only needed on Windows" }
  }
}

def state-dir []: nothing -> path { $env.LOCALAPPDATA | path join agent-bridge }
def bridge-pidfile []: nothing -> path { state-dir | path join bridge.pid }
def forward-dir []: nothing -> path { state-dir | path join forward }

def forward-pidfiles []: nothing -> list<path> {
  if not (forward-dir | path exists) { return [] }
  ls (forward-dir) | where name ends-with ".pid" | get name
}

def bridge-script []: nothing -> path {
  # path expand resolves the dotfiles symlink to the real checkout.
  $module_dir | path expand | path join ../../powershell/agent-bridge.ps1 | path expand
}

# PID recorded in $file if that process is still alive (and is $name), else null.
def live-pid [file: path, name: string]: nothing -> any {
  if not ($file | path exists) { return null }
  let pid = (open --raw $file | str trim | into int)
  if (ps | where pid == $pid and name =~ $name | is-empty) {
    rm -f $file
    return null
  }
  $pid
}

# Bridge is considered running if its TCP port is listening (covers `agent-bridge run` too).
def bridge-listening [port: int]: nothing -> bool {
  try { (^pwsh -NoProfile -Command $"[bool]\(Get-NetTCPConnection -State Listen -LocalPort ($port) -ErrorAction SilentlyContinue\)" | str trim) == "True" } catch { false }
}

# nushell's `kill` decodes taskkill's output as UTF-8, which fails on non-English Windows.
def stop-pid [pid: int] {
  ^pwsh -NoProfile -Command $"Stop-Process -Id ($pid) -Force -ErrorAction SilentlyContinue"
}

# Start a process detached from this shell (no console window); returns its PID.
def spawn-detached [exe: string, args: list<string>]: nothing -> int {
  let quoted = ($args | each {|a| $"'($a | str replace --all "'" "''")'" } | str join ',')
  ^pwsh -NoProfile -Command $"\(Start-Process -FilePath '($exe)' -ArgumentList ($quoted) -WindowStyle Hidden -PassThru\).Id"
  | str trim | into int
}

def wait-alive [pid: int, label: string, hint: string, --grace: duration = 500ms] {
  sleep $grace
  if (ps | where pid == $pid | is-empty) {
    error make { msg: $"($label): exited right after start. ($hint)" }
  }
}

# Run the bridge in the foreground (for debugging; Ctrl+C to stop)
export def "agent-bridge run" [--port: int = $default_port] {
  assert-windows
  ^pwsh -NoProfile -File (bridge-script) -GpgExtraPort $port -Verbose
}

# Start the bridge in the background
export def "agent-bridge start" [--port: int = $default_port] {
  assert-windows
  if (live-pid (bridge-pidfile) pwsh) != null or (bridge-listening $port) {
    print "agent-bridge: already running"
    return
  }
  mkdir (state-dir)
  let pid = (spawn-detached pwsh ["-NoProfile" "-File" (bridge-script) "-GpgExtraPort" ($port | into string)])
  wait-alive $pid agent-bridge "Run `agent-bridge run` to see the error."
  $pid | save -f (bridge-pidfile)
  print $"agent-bridge: started \(pid ($pid)\)"
}

# Stop the bridge and every gpg forward that depends on it
export def "agent-bridge stop" [] {
  assert-windows
  for f in (forward-pidfiles) {
    gpg-forward stop ($f | path parse | get stem)
  }
  let pid = (live-pid (bridge-pidfile) pwsh)
  if $pid == null {
    print "agent-bridge: not running"
    return
  }
  stop-pid $pid
  rm -f (bridge-pidfile)
  print "agent-bridge: stopped"
}

# Show the bridge and active gpg forwards
export def "agent-bridge status" []: nothing -> table {
  assert-windows
  let bridge = [{ kind: bridge, target: localhost, pid: (live-pid (bridge-pidfile) pwsh) }]
  let forwards = (forward-pidfiles | each {|f|
    let host = ($f | path parse | get stem)
    { kind: gpg-forward, target: $host, pid: (live-pid $f ssh) }
  })
  $bridge | append $forwards
}

# Forward local gpg-agent (extra socket) to <host> until `gpg-forward stop <host>`
export def "gpg-forward start" [
  host: string
  --remote-socket: string  # default: `gpgconf --list-dirs agent-socket` on the remote
  --port: int = $default_port
] {
  assert-windows
  if (live-pid (bridge-pidfile) pwsh) == null and not (bridge-listening $port) {
    agent-bridge start --port $port
  }
  let pidfile = (forward-dir | path join $"($host).pid")
  if (live-pid $pidfile ssh) != null {
    print $"gpg-forward: already forwarding to ($host)"
    return
  }
  let remote = if $remote_socket != null { $remote_socket } else {
    # the socket dir under /run/user/<uid> does not exist unless gpg-agent has run there;
    # done as a separate call and ignored on failure, since the remote login shell may be sh or nushell
    try { ^ssh -o BatchMode=yes -o ForwardAgent=no $host gpgconf --create-socketdir } catch { }
    ^ssh -o BatchMode=yes -o ForwardAgent=no $host gpgconf --list-dirs agent-socket | str trim
  }
  mkdir (forward-dir)
  let pid = (spawn-detached ssh [
    "-N"
    "-o" "BatchMode=yes"
    "-o" "ForwardAgent=no"
    "-o" "ExitOnForwardFailure=yes"
    "-o" "ServerAliveInterval=30"
    "-R" $"($remote):127.0.0.1:($port)"
    $host
  ])
  wait-alive $pid gpg-forward $"Try: ssh -N -R ($remote):127.0.0.1:($port) ($host)" --grace 5sec
  $pid | save -f $pidfile
  print $"gpg-forward: ($host):($remote) <- 127.0.0.1:($port) \(pid ($pid)\)"
}

# Stop forwarding gpg-agent to <host>
export def "gpg-forward stop" [host: string] {
  assert-windows
  let pidfile = (forward-dir | path join $"($host).pid")
  let pid = (live-pid $pidfile ssh)
  if $pid == null {
    print $"gpg-forward: not forwarding to ($host)"
    return
  }
  stop-pid $pid
  rm -f $pidfile
  print $"gpg-forward: stopped ($host)"
}
