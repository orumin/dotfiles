# agent-bridge

On-demand bridges that let SSH clients and remote hosts use **gpg-agent on Windows**
(Gpg4win / GnuPG for Windows).

GnuPG on Windows exposes its agent only through

- the Win32-OpenSSH named pipe `\\.\pipe\openssh-ssh-agent` (`enable-win32-openssh-support`), and
- libassuan *emulated* socket files (`S.gpg-agent.*`: a TCP port + 16-byte nonce),

neither of which can be used directly by WezTerm's `LibSsh` backend (AF_UNIX only)
or by `ssh.exe`'s `RemoteForward`. `agent-bridge.ps1` closes that gap.

| listener | upstream | used by |
|---|---|---|
| AF_UNIX `%LOCALAPPDATA%\agent-bridge\ssh-agent.sock` | `\\.\pipe\openssh-ssh-agent` | WezTerm SshDomain (`LibSsh`): authentication **and** `ForwardAgent` |
| TCP `127.0.0.1:47101` | `S.gpg-agent.extra` (sends the nonce) | `ssh.exe -R <remote S.gpg-agent>:127.0.0.1:47101` |

Nothing runs permanently: start/stop it from nushell when needed.

## Files

- `powershell/agent-bridge.ps1` — the bridge (PowerShell 7+)
- `nushell/functions/agent-bridge.nu` — nushell commands to control it

## Usage (nushell)

```nu
agent-bridge start          # start the bridge in the background
gpg-forward start remoteA   # forward gpg-agent to `remoteA` (Host in ~/.ssh/config)
gpg-forward start remoteB   # several hosts at once, each independent
gpg-forward stop remoteA
agent-bridge status         # bridge + active forwards
agent-bridge stop           # stops every forward, then the bridge
agent-bridge run            # foreground with -Verbose, for debugging
```

`gpg-forward start <host>` asks the remote for its socket path
(`gpgconf --list-dirs agent-socket`); override with `--remote-socket`.
Use `--port` on both commands to change the TCP port.

Processes are detached from the shell (they survive `exit`).
PIDs are kept under `%LOCALAPPDATA%\agent-bridge\`.

## Requirements

### Windows

- PowerShell 7+ (`pwsh`)
- `gpg-agent.conf`: `enable-win32-openssh-support`
- WezTerm: `wezterm/wezterm.lua` sets `ssh_backend = 'LibSsh'` and, on Windows, points every
  SshDomain's `identityagent` at the bridge socket (`ssh.exe` keeps using the named pipe)
- `~/.ssh/config`: `ForwardAgent yes` for hosts whose ssh-agent should be forwarded by WezTerm
- Do not keep a `RemoteForward` for the gpg socket in `~/.ssh/config` for the same host;
  it conflicts with `gpg-forward`
- The first connection to a host must be made interactively (host key confirmation),
  since `gpg-forward` uses `BatchMode=yes`

### Remote

- `sshd_config`: `StreamLocalBindUnlink yes`
- gpg-agent must not be auto-started on the remote, otherwise it occupies the socket path:
  add `no-autostart` to `~/.gnupg/gpg.conf`
- Import your public key on the remote, otherwise `gpg -K` lists nothing:
  `gpg --export <fpr> | ssh <host> gpg --import`

## Notes

- While the bridge is stopped, WezTerm SshDomain authentication via `IdentityAgent` fails.
- WezTerm must be restarted (not just config-reloaded) after changing SshDomain settings.
- The TCP listener is bound to loopback but is reachable by other local users.
  It only reaches the restricted *extra* socket; never forward the plain `S.gpg-agent`.
- If the bridge is killed, its socket file is left behind; the next start removes it.
- `gpg: problem with fast path key listing: Forbidden - ignored` on the remote is expected:
  the forwarded *extra* socket is restricted, and gpg falls back to per-key queries.
