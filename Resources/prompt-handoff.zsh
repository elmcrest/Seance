# Loaded alongside Ghostty's integration in the original interactive zsh.
_seance_install_prompt_handoff() {
    builtin emulate -L zsh
    [[ -o interactive && -p $SEANCE_PROMPT_PIPE ]] || return
    typeset -g _seance_prompt_pipe=$SEANCE_PROMPT_PIPE
    unset SEANCE_PROMPT_PIPE
    builtin zmodload zsh/system || return
    typeset -gi _seance_prompt_fd
    builtin sysopen -rw -o cloexec,nonblock -u _seance_prompt_fd -- "$_seance_prompt_pipe" || return
    builtin zle -N _seance_open_conversation
    builtin zle -F -w $_seance_prompt_fd _seance_open_conversation
}

_seance_open_conversation() {
    builtin emulate -L zsh
    local token request directory
    IFS= builtin read -ru "$1" token || return
    [[ ${#token} == 36 && $token != *[^0-9A-F-]* ]] || return
    [[ $CONTEXT == start && -z $BUFFER && -z $PREBUFFER && $KEYMAP != isearch ]] || return
    request=${_seance_prompt_pipe:h}/$token
    [[ -f $request ]] || return
    IFS= builtin read -rd '' directory 2>/dev/null < "$request" || return
    /bin/mv "$request" "$request.claimed" 2>/dev/null || return
    # An interrupted child should return to this editor without swallowing the next key.
    setopt localtraps
    trap ":" INT
    builtin zle -I
    builtin cd -- "$directory"
    # This widget runs the foreground command outside the normal preexec hook.
    builtin printf '\033]133;C\007' > /dev/tty
    SEANCE_RESUME_DIRECTORY=$directory "$SEANCE_HELPER" run-resume </dev/tty >/dev/tty 2>&1
    builtin printf '\033]133;D;%d\007' "$?" > /dev/tty
    builtin zle reset-prompt
}
_seance_install_prompt_handoff
