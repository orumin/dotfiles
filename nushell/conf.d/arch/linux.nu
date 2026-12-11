#!/usr/bin/env nu

let is_wsl: bool = (uname | get kernel-release | str contains "WSL")

if $is_wsl {
  print ('Is this WSL?: ' + ($is_wsl | into string))
  $env.config.shell_integration.osc133 = false
} else if (which gpg-agent | is-not-empty) {
  $env.GPG_TTY = (tty)
  let fwd_sock = ($env.HOME | path join ".ssh/agent.sock")
  if ($env.SSH_AUTH_SOCK? | is-empty) or (not ($env.SSH_AUTH_SOCK | path exists)) {
    if ($fwd_sock | path exists) {
      $env.SSH_AUTH_SOCK = $fwd_sock
    } else {
      $env.SSH_AUTH_SOCK = (gpgconf --list-dirs agent-ssh-socket)
    }
  }
}
