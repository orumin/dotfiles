#Requires -Version 7.0
<#
.SYNOPSIS
  Bridge gpg-agent on Windows to clients that need a native AF_UNIX socket or plain TCP.

.DESCRIPTION
  ssh : AF_UNIX socket   -> \\.\pipe\openssh-ssh-agent
        (gpg-agent enable-win32-openssh-support)
        For WezTerm's LibSsh backend (IdentityAgent), including agent forwarding.
  gpg : 127.0.0.1:<port> -> S.gpg-agent.extra
        (libassuan emulated socket file: "<port>\n" + 16-byte nonce)
        For ssh.exe RemoteForward.

  Usually started/stopped via the nushell commands in nushell/functions/agent-bridge.nu.
#>
[CmdletBinding()]
param(
  [string]$SshSocket = (Join-Path $env:LOCALAPPDATA 'agent-bridge\ssh-agent.sock'),
  [string]$SshPipe = 'openssh-ssh-agent',
  [int]$GpgExtraPort = 47101, # 0 disables the gpg extra bridge
  [string]$GpgExtraSocket
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not $GpgExtraSocket) {
  $GpgExtraSocket = [Uri]::UnescapeDataString((& gpgconf --list-dirs agent-extra-socket))
}

Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.IO.Pipes;
using System.Threading.Tasks;

public static class AgentRelay {
  const int MaxMessage = 256 * 1024;

  static async Task<bool> ReadExact(Stream s, byte[] buf, int off, int len) {
    while (len > 0) {
      int n = await s.ReadAsync(buf, off, len);
      if (n == 0) return false;
      off += n; len -= n;
    }
    return true;
  }

  // One length-prefixed ssh-agent message (header included), or null on clean EOF.
  static async Task<byte[]> ReadMessage(Stream s) {
    var hdr = new byte[4];
    if (!await ReadExact(s, hdr, 0, 4)) return null;
    int len = (hdr[0] << 24) | (hdr[1] << 16) | (hdr[2] << 8) | hdr[3];
    if (len <= 0 || len > MaxMessage) throw new InvalidDataException("bad agent message length: " + len);
    var msg = new byte[4 + len];
    Buffer.BlockCopy(hdr, 0, msg, 0, 4);
    if (!await ReadExact(s, msg, 4, len)) throw new EndOfStreamException();
    return msg;
  }

  // gpg-agent's Win32-OpenSSH pipe serves one client at a time, so hold it
  // only for a single request/response, never while the client is idle.
  public static async Task Serve(Stream down, string pipeName) {
    while (true) {
      var req = await ReadMessage(down);
      if (req == null) return;
      using (var up = new NamedPipeClientStream(".", pipeName, PipeDirection.InOut, PipeOptions.Asynchronous)) {
        await up.ConnectAsync(5000);
        await up.WriteAsync(req, 0, req.Length);
        var res = await ReadMessage(up);
        if (res == null) throw new EndOfStreamException("agent closed the pipe");
        await down.WriteAsync(res, 0, res.Length);
      }
    }
  }
}
'@

function Get-AssuanEndpoint([string]$Path) {
  $bytes = [IO.File]::ReadAllBytes($Path)
  $nl = [Array]::IndexOf($bytes, [byte]10)
  if ($nl -lt 1 -or $bytes.Length -lt $nl + 1 + 16) {
    throw "unexpected assuan socket file: $Path"
  }
  @{
    Port  = [int][Text.Encoding]::ASCII.GetString($bytes, 0, $nl)
    Nonce = [byte[]]$bytes[($nl + 1)..($nl + 16)]
  }
}

function Connect-GpgExtraUpstream {
  # The port/nonce change whenever gpg-agent restarts, so re-read per connection.
  # If gpg-agent is not running, launch it once and retry.
  for ($attempt = 0; ; $attempt++) {
    $tcp = [Net.Sockets.TcpClient]::new()
    try {
      $ep = Get-AssuanEndpoint $GpgExtraSocket
      $tcp.Connect([Net.IPAddress]::Loopback, $ep.Port)
      $stream = $tcp.GetStream()
      $stream.Write($ep.Nonce, 0, $ep.Nonce.Length)
      return $stream
    } catch {
      $tcp.Dispose()
      if ($attempt -ge 1) { throw }
      & gpgconf --launch gpg-agent | Out-Null
    }
  }
}

function New-UnixListener([string]$Path) {
  New-Item -ItemType Directory -Force (Split-Path $Path) | Out-Null
  if (Test-Path $Path) {
    # Refuse to start if another bridge is live; otherwise remove the stale file.
    $probe = [Net.Sockets.Socket]::new(
      [Net.Sockets.AddressFamily]::Unix, [Net.Sockets.SocketType]::Stream, [Net.Sockets.ProtocolType]::Unspecified)
    try {
      $probe.Connect([Net.Sockets.UnixDomainSocketEndPoint]::new($Path))
      throw "agent-bridge is already running: $Path"
    } catch [Net.Sockets.SocketException] {
      Remove-Item $Path -Force
    } finally {
      $probe.Dispose()
    }
  }
  $sock = [Net.Sockets.Socket]::new(
    [Net.Sockets.AddressFamily]::Unix, [Net.Sockets.SocketType]::Stream, [Net.Sockets.ProtocolType]::Unspecified)
  $sock.Bind([Net.Sockets.UnixDomainSocketEndPoint]::new($Path))
  $sock.Listen(16)
  $sock
}

function New-LoopbackListener([int]$Port) {
  $sock = [Net.Sockets.Socket]::new(
    [Net.Sockets.AddressFamily]::InterNetwork, [Net.Sockets.SocketType]::Stream, [Net.Sockets.ProtocolType]::Tcp)
  $sock.Bind([Net.IPEndPoint]::new([Net.IPAddress]::Loopback, $Port))
  $sock.Listen(16)
  $sock
}

$listeners = @(
  @{ Name = 'ssh'; Socket = (New-UnixListener $SshSocket); Upstream = $null; Task = $null }
)
if ($GpgExtraPort -gt 0) {
  $listeners += @{ Name = 'gpg'; Socket = (New-LoopbackListener $GpgExtraPort); Upstream = ${function:Connect-GpgExtraUpstream}; Task = $null }
}
$sessions = [Collections.Generic.List[object]]::new()

try {
  while ($true) {
    foreach ($l in $listeners) {
      if ($null -eq $l.Task) { $l.Task = $l.Socket.AcceptAsync() }
    }
    # 1s timeout keeps Ctrl+C responsive and lets finished sessions be reaped.
    [void][Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]@($listeners.Task), 1000)

    foreach ($l in $listeners) {
      if (-not $l.Task.IsCompleted) { continue }
      $t = $l.Task
      $l.Task = $null
      if ($t.IsFaulted) {
        Write-Warning "[$($l.Name)] accept failed: $($t.Exception.InnerException.Message)"
        continue
      }
      $down = [Net.Sockets.NetworkStream]::new($t.Result, $true)
      # All I/O runs on the .NET thread pool; this loop only accepts and reaps.
      if ($null -eq $l.Upstream) {
        # ssh: relay message by message, opening the agent pipe per request.
        $session = @{ Name = $l.Name; Streams = @($down); Tasks = @([AgentRelay]::Serve($down, $SshPipe)) }
      } else {
        try {
          $up = & $l.Upstream
        } catch {
          Write-Warning "[$($l.Name)] upstream connect failed: $_"
          $down.Dispose()
          continue
        }
        $session = @{ Name = $l.Name; Streams = @($down, $up); Tasks = @($down.CopyToAsync($up), $up.CopyToAsync($down)) }
      }
      $sessions.Add($session)
      Write-Verbose "[$($l.Name)] connected (active: $($sessions.Count))"
    }

    for ($i = $sessions.Count - 1; $i -ge 0; $i--) {
      $s = $sessions[$i]
      $done = @($s.Tasks | Where-Object IsCompleted)
      if ($done.Count -eq 0) { continue }
      foreach ($d in $done | Where-Object IsFaulted) {
        Write-Warning "[$($s.Name)] $($d.Exception.InnerException.Message)"
      }
      foreach ($st in $s.Streams) { $st.Dispose() }
      $sessions.RemoveAt($i)
      Write-Verbose "[$($s.Name)] closed (active: $($sessions.Count))"
    }
  }
} finally {
  foreach ($s in $sessions) { foreach ($st in $s.Streams) { $st.Dispose() } }
  foreach ($l in $listeners) { $l.Socket.Dispose() }
  Remove-Item $SshSocket -Force -ErrorAction SilentlyContinue
}
