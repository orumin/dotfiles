#!/usr/bin/env nu

$env.config.shell_integration.osc133 = false
$env.COLORTERM = "truecolor"
$env.HOME = $env.USERPROFILE

$env.config.keybindings = $env.config.keybindings | append {
  modifier: control
  keycode: char_u5b
  mode: vi_insert
  event: { send: ViChangeMode mode: normal }
}

# keep the forwarded agent socket set by sshd when logged in via ssh -A
if ($env.SSH_CONNECTION? | is-empty) or ($env.SSH_AUTH_SOCK? | is-empty) {
  $env.SSH_AUTH_SOCK = '\\.\pipe\openssh-ssh-agent'
}
