# Add HPC scripts e.g. mqsub to the path
export PATH="/mnt/hpccs01/work/microbiome/sw/hpc_scripts/bin:$PATH"
# Add zellij
export PATH="/work/microbiome/sw/zellij:$PATH"
# Add general software from pixi
# export PATH="/pkg/cmr/sw/pixi_central/.pixi/envs/default/bin:$PATH"
alias aws='pixi run --manifest-path /pkg/cmr/sw/pixi_central/pixi.toml aws'
alias mksquashfs='pixi run --manifest-path /pkg/cmr/sw/pixi_central/pixi.toml mksquashfs'

# function for command prompt and email notification of job completion
function notify { command "$@" && success || fail; }

# Save all the history, see https://debian-administration.org/article/543/Bash_eternal_history
export HISTTIMEFORMAT="%F %T "
PROMPT_COMMAND="${PROMPT_COMMAND:+$PROMPT_COMMAND ; }"'echo $$ $USER \
               "$(history 1)" >> ~/.bash_eternal_history'

# Setup snakemake config directories so it interfaces well with the PBS system
mkdir -p ~/.config/snakemake
(cd ~/.config/snakemake && ln -sf /work/microbiome/sw/hpc_scripts/snakemake_configs/* . )


### Below copied from my .bashrc after running conda init
# >>> conda initialize >>>
# !! Contents within this block are managed by 'conda init' !!
__conda_setup="$('/mnt/weka/pkg/cmr/sw/conda/bin/conda' 'shell.bash' 'hook' 2> /dev/null)"
if [ $? -eq 0 ]; then
    eval "$__conda_setup"
else
    if [ -f "/mnt/weka/pkg/cmr/sw/conda/etc/profile.d/conda.sh" ]; then
        . "/mnt/weka/pkg/cmr/sw/conda/etc/profile.d/conda.sh"
    else
        export PATH="/mnt/weka/pkg/cmr/sw/conda/bin:$PATH"
    fi
fi
unset __conda_setup
# <<< conda initialize <<<

# grep for /work/microbiome/conda in my .bashrc. If found, echo "WARNING"
grep -q '/work/microbiome/conda' ~/.bashrc && echo "NOTE: It appears you are using the old central conda environment, which is slower and not maintained. See https://docs.google.com/document/d/1juH6vPKy54hpYeyfonrwm8X-5zCtmsvfZdEAcpiiOVk/edit?tab=t.0#heading=h.y6gg9tyzpy06" >&2


# Setup for mqinteractive. If interactive and latest.sh exists, load 'er up.
# To solve the issue of ssh-to-job to interactive job acting like starting an interactive, we need different logic to test it. Using the $HOSTNAME will work, and we’ll just have to deal with it down the track if we end up getting more interactive hosts
# Only do this once per job, in the first shell: shells started from it (tmux
# or screen panes, subshells) inherit MQINTERACTIVE_LATEST_DONE and keep the
# directory they were started in, instead of all jumping back to where
# mqinteractive was run.
if [[ -z ${MQINTERACTIVE_LATEST_DONE:-} ]] && ([[ ${PBS_ENVIRONMENT} == "PBS_INTERACTIVE" ]] || [[ ${HOSTNAME} == "cpu1n001" ]] || [[ ${HOSTNAME} == "gpu1n001" ]]) && [[ -f $HOME/.hpc_scripts/mqinteractive_scripts/latest.sh ]]; then
    export MQINTERACTIVE_LATEST_DONE=1
    source $HOME/.hpc_scripts/mqinteractive_scripts/latest.sh
fi

# Add mqinteractive as an alias, so that the history is saved before running mqinteractive
alias mqinteractive='history -a; real-mqinteractive'
# qsub -I does not propagate window resizes, so the pty keeps the size from when the job started.
# Ask the terminal for its real size (CSI 18t) and apply it. Run by hand after resizing the window.
mqfixsize() {
  local reply rows cols
  printf '\e[18t'
  if read -r -s -d t -t 2 reply; then
    reply=${reply#*;}; rows=${reply%%;*}; cols=${reply#*;}
    [[ $rows =~ ^[0-9]+$ && $cols =~ ^[0-9]+$ ]] && stty rows "$rows" cols "$cols"
  fi
}

# Run mqyolo in a new tmux session, so ctrl characters work correctly within interactive PBS jobs
mqyt() {
  mqfixsize
  tmux new-session -s "mqyolo-${PWD##*/}-$(printf '%02d' $((RANDOM % 100)))" -c "$PWD" mqyolo "$@"
}

# Run htop in a new tmux session, so ctrl characters work correctly within interactive PBS jobs
mqhtop() {
  mqfixsize
  tmux new-session -s "mqhtop-$(printf '%02d' $((RANDOM % 100)))" -c "$PWD" htop "$@"
}


# Run htop in a new tmux session, so ctrl characters work correctly within interactive PBS jobs
mqhtopme() {
  mqfixsize
  tmux new-session -s "mqhtop-$(printf '%02d' $((RANDOM % 100)))" -c "$PWD" htop -u $USER "$@"
}
