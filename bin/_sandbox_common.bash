# _sandbox_common.bash - shared Apptainer/Singularity sandbox construction.
#
# Sourced by mqyolo (interactive AI tool sandbox) and mqsandbox (generic
# command runner, used to box in PBS jobs submitted via `mqsub --sandbox`).
# Keeping the bind/env logic in one place means an interactive session and the
# jobs it submits enforce *exactly* the same filesystem constraints:
#   - the working directory:  read-write
#   - /tmp, /var/tmp:         read-write
#   - HPC data mounts, /etc:  read-only
#   - deny-listed paths:      not visible at all (anti-exfiltration), with a
#                             small read-only exception list — see SANDBOX_DENY_*
#   - everything else:        not visible (--contain)
#   - $HOME:                  ephemeral, dotfiles symlinked from the real home
#
# This file is not executable and has no effect on its own. Consumers source it
# and call the functions below, which populate the shared arrays/variables:
#   RUNTIME          apptainer|singularity
#   CONTAINER_HOME   ephemeral home dir (caller is responsible for cleanup trap)
#   BIND_ARGS        array of --bind ... arguments
#   ENV_ARGS         array of --env ... arguments
#   CONTAINER_PATH   value used for PATH inside the container

# ---------------------------------------------------------------------------
# sandbox_detect_runtime
#   Sets RUNTIME to apptainer (preferred) or singularity, or exits 1.
# ---------------------------------------------------------------------------
sandbox_detect_runtime() {
    if command -v apptainer &>/dev/null; then
        RUNTIME=apptainer
    elif command -v singularity &>/dev/null; then
        RUNTIME=singularity
    else
        echo "Error: neither apptainer nor singularity found in PATH" >&2
        exit 1
    fi
}

# ---------------------------------------------------------------------------
# sandbox_require_sif SIF
#   Verifies the container image exists, or exits 1 with build instructions.
# ---------------------------------------------------------------------------
sandbox_require_sif() {
    local sif="$1"
    if [[ ! -f "$sif" ]]; then
        echo "Error: container image not found: $sif" >&2
        echo "Build it with:" >&2
        echo "  apptainer build --fakeroot ai_tool.sif ai_tool.def" >&2
        exit 1
    fi
}

# ---------------------------------------------------------------------------
# sandbox_make_home
#   Creates the ephemeral container home in CONTAINER_HOME and binds it as
#   /container_home (HOME inside the container). The CALLER must arrange for
#   `rm -rf "$CONTAINER_HOME"` on exit (see the trap in mqyolo/mqsandbox).
# ---------------------------------------------------------------------------
sandbox_make_home() {
    CONTAINER_HOME="$(mktemp -d)"
    BIND_ARGS+=(--bind "${CONTAINER_HOME}:/container_home:rw")
}

# ---------------------------------------------------------------------------
# Anti-exfiltration deny-list.
#   Host paths that must NOT be exposed inside the sandbox at all — not even
#   read-only — so a compromised/over-eager AI (or a job it submits) cannot read
#   and exfiltrate them. SANDBOX_RO_ALLOW_PATHS are read-only EXCEPTIONS carved
#   back out of the denied trees because the sandbox legitimately needs them:
#   shared tools (/work/microbiome/sw is even on PATH) and reference databases.
#   Enforcement lives in sandbox_build_binds (the wholesale mount list and the
#   /proc/mounts loop skip denied paths; denied paths nested under a still-exposed
#   parent are shadowed by an empty dir, then the exceptions are re-bound on top).
# ---------------------------------------------------------------------------
SANDBOX_DENY_PATHS=(/scratch /work/microbiome)
SANDBOX_RO_ALLOW_PATHS=(/work/microbiome/sw /work/microbiome/db)

# Common top-level HPC data mounts bound read-only (when present) so their
# parent directories are visible inside the container. sandbox_build_binds skips
# any entry that is deny-listed, or whose realpath resolves into a denied tree /
# sshfs mount (e.g. a workstation /work symlinked onto an sshfs mount).
SANDBOX_WHOLESALE_BIND_DIRS=(/home /mnt /pkg /external /scratch /nfs /data /storage /projects /work /project)

# ---------------------------------------------------------------------------
# The deny/allow lists above are written as the LOGICAL paths users see
# (/scratch, /work/microbiome). On this HPC those are aliases onto canonical
# filesystem paths — /scratch -> /mnt/weka/scratch, /work/microbiome ->
# /mnt/hpccs01/work/microbiome — and the SAME data is reachable through both.
# Denying only the logical path leaves the canonical one exposed:
#   - the /proc/mounts loop binds /mnt/weka/scratch read-only (it is a real
#     mountpoint and sandbox_path_denied did not recognise it), and
#   - /mnt/hpccs01/work/microbiome shows through the wholesale /mnt:ro bind.
# sandbox_home_dotfiles makes this reachable in practice: it rewrites home
# symlinks like ~/s and ~/m to their `readlink -f` canonical target, pointing
# straight at the un-denied alias. Append each entry's realpath so both aliases
# are covered everywhere sandbox_path_denied is consulted (the /proc/mounts skip
# AND the nested-path shadow loop in sandbox_build_binds).
sandbox_add_canonical_deny_paths() {
    local _p _rp
    local -a _extra
    _extra=()
    for _p in "${SANDBOX_DENY_PATHS[@]}"; do
        _rp="$(realpath "$_p" 2>/dev/null || true)"
        [[ -n "$_rp" && "$_rp" != "$_p" ]] && _extra+=("$_rp")
    done
    SANDBOX_DENY_PATHS+=("${_extra[@]+"${_extra[@]}"}")
    _extra=()
    for _p in "${SANDBOX_RO_ALLOW_PATHS[@]}"; do
        _rp="$(realpath "$_p" 2>/dev/null || true)"
        [[ -n "$_rp" && "$_rp" != "$_p" ]] && _extra+=("$_rp")
    done
    SANDBOX_RO_ALLOW_PATHS+=("${_extra[@]+"${_extra[@]}"}")
}
sandbox_add_canonical_deny_paths

# ---------------------------------------------------------------------------
# Remote FUSE filesystems (sshfs) — denied by default.
#   mqyolo/mqsandbox may run on a workstation that sshfs-mounts remote trees
#   (e.g. /work/projects from a fileserver, some of it sensitive). That remote
#   data must NOT be exposed inside the sandbox at all — not even read-only —
#   unless the user expressly opts a path back in with --ro-paths / --rw-paths.
#   Unlike the static SANDBOX_DENY_PATHS these mountpoints are host-specific, so
#   they are discovered from /proc/mounts (field 3 is the fstype). Once collected
#   into SANDBOX_DENY_MOUNTS they are treated EXACTLY like the deny-list:
#   sandbox_path_denied reports them denied (so the wholesale and per-mountpoint
#   binds in sandbox_build_binds skip them) and the shadow loop there covers any
#   nested one that would otherwise leak through a still-exposed parent's
#   recursive bind. --ro-paths/--rw-paths are bound afterwards, so an explicit
#   opt-in still re-exposes a chosen sub-path.
#
# The fstype is matched as /proc/mounts prints it; sshfs appears as "fuse.sshfs"
# (and, more rarely, plain "sshfs"). Collected once at source time — the mount
# table is stable for the life of a launch, mirroring sandbox_add_canonical_deny_paths.
# ---------------------------------------------------------------------------
SANDBOX_DENY_MOUNT_FSTYPE_REGEX='(^|\.)sshfs$'
SANDBOX_DENY_MOUNTS=()
sandbox_collect_remote_deny_mounts() {
    local mounts="${1:-/proc/mounts}"
    SANDBOX_DENY_MOUNTS=()
    [[ -r "$mounts" ]] || return 0
    local _ mountpoint fstype _rest
    while read -r _ mountpoint fstype _rest; do
        [[ "$fstype" =~ $SANDBOX_DENY_MOUNT_FSTYPE_REGEX ]] || continue
        SANDBOX_DENY_MOUNTS+=("$mountpoint")
    done < "$mounts"
}
sandbox_collect_remote_deny_mounts

# ---------------------------------------------------------------------------
# sandbox_path_denied PATH
#   True (0) if PATH is inside a SANDBOX_DENY_PATHS prefix or a discovered
#   SANDBOX_DENY_MOUNTS (sshfs) mount, and NOT inside a SANDBOX_RO_ALLOW_PATHS
#   exception; false (1) otherwise.
# ---------------------------------------------------------------------------
sandbox_path_denied() {
    local p="$1" d a
    for a in "${SANDBOX_RO_ALLOW_PATHS[@]+"${SANDBOX_RO_ALLOW_PATHS[@]}"}"; do
        [[ "$p" == "$a" || "$p" == "$a"/* ]] && return 1
    done
    for d in "${SANDBOX_DENY_PATHS[@]+"${SANDBOX_DENY_PATHS[@]}"}" \
             "${SANDBOX_DENY_MOUNTS[@]+"${SANDBOX_DENY_MOUNTS[@]}"}"; do
        [[ "$p" == "$d" || "$p" == "$d"/* ]] && return 0
    done
    return 1
}

# ---------------------------------------------------------------------------
# sandbox_add_default_scratch_paths [NON_SENSITIVE_DIR]
#   Appends the per-user "non_sensitive" scratch defaults to the caller's
#   RO_PATHS / RW_PATHS arrays (which both mqyolo and mqsandbox populate before
#   calling sandbox_build_binds):
#     /scratch/microbiome/$USER/non_sensitive          -> read-only  (when present)
#     /scratch/microbiome/$USER/non_sensitive/scratch  -> read-write (when present)
#     /scratch/microbiome/$USER/non_sensitive/tmp      -> read-write (when present)
#   The writable subdirs are SANDBOX_SCRATCH_RW_SUBDIRS. Literal /scratch/... paths
#   are appended (symlinks preserved) so they appear at the same path inside the
#   container; sandbox_build_binds binds rw paths after ro ones, so a writable
#   subdir wins over its read-only parent. mqyolo also forwards these to the broker,
#   so submitted jobs inherit the same binds. The base dir defaults to the current
#   user's tree; pass NON_SENSITIVE_DIR to override (used by tests). No-op when the
#   default is used and $USER is unset, or when the trees do not exist on this host.
# ---------------------------------------------------------------------------
SANDBOX_SCRATCH_RW_SUBDIRS=(scratch tmp)

sandbox_add_default_scratch_paths() {
    local ns="${1:-}" _sub
    if [[ -z "$ns" ]]; then
        [[ -n "${USER:-}" ]] || return 0
        ns="/scratch/microbiome/${USER}/non_sensitive"
    fi
    [[ -d "$ns" ]] && RO_PATHS+=("$ns")
    for _sub in "${SANDBOX_SCRATCH_RW_SUBDIRS[@]}"; do
        [[ -d "${ns}/${_sub}" ]] && RW_PATHS+=("${ns}/${_sub}")
    done
    return 0
}

# ---------------------------------------------------------------------------
# NVIDIA GPU support.
#   A CUDA program needs three things, from three different places:
#     - the CUDA runtime (libcudart): ships in the conda/pixi env, always present
#     - the driver userspace lib (libcuda.so, libnvidia-*): comes from the HOST
#       driver install, only ever /usr/lib64 on the node
#     - the device nodes (/dev/nvidia*): the kernel interface
#   `--contain` gives the container a minimal /dev and none of the host's
#   /usr/lib64, so the last two vanish. CUDA then reports
#   `cudaErrorInsufficientDriver` — "driver version is insufficient" — because
#   cudaDriverGetVersion() returns 0 with no driver reachable. That reads like
#   version skew but is really "no driver at all", and it hits every CUDA
#   workload run in the sandbox (semibin-gpu, comebin-gpu, taxvamb-gpu, ...)
#   even though PBS allocated a real GPU and set CUDA_VISIBLE_DEVICES.
#
#   apptainer/singularity `--nv` is the mechanism for this: it resolves the host
#   driver libraries (nvliblist.conf + ldconfig) and the nvidia binaries
#   (nvidia-smi) and binds them in. We add it whenever the host actually has an
#   NVIDIA driver, so GPU jobs work while CPU-only login nodes are untouched
#   (`--nv` on a driverless host only warns).
#
#   `--nv` also binds the device nodes itself under `--contain`, so we do NOT bind
#   them here. That was tried: it is redundant and produces a "Skipping
#   /dev/nvidiaN bind mount: already mounted" warning per device on every GPU job
#   (13 lines on an 8-GPU A100 node), which then lands in every snakemake log. The
#   runtime's own list is a superset of anything we would write — a verification
#   run on gpu0n008 came up with /dev/nvidia-nvlink and /dev/nvidia-nvswitch0-5
#   bound as well, which are not in SANDBOX_GPU_DEVICE_GLOBS. If a future runtime
#   ever stops doing this, CUDA fails with the cudaErrorInsufficientDriver
#   signature described above and `ls /dev/nvidia*` inside the sandbox is empty.
#
#   The globs below are therefore used for DETECTION ONLY: a device node is what a
#   compute node with a loaded driver has. Detection deliberately runs where the
#   container is launched, i.e. on the compute node inside the PBS job for
#   `mqsub --sandbox`, not at submit time. MQSANDBOX_NV=0 forces it off,
#   MQSANDBOX_NV=1 forces it on (e.g. a host whose device nodes appear on first use).
# ---------------------------------------------------------------------------
SANDBOX_GPU_DEVICE_GLOBS=(
    '/dev/nvidia[0-9]*'
    '/dev/nvidiactl'
    '/dev/nvidia-uvm'
    '/dev/nvidia-uvm-tools'
    '/dev/nvidia-modeset'
    '/dev/nvidia-caps'
)

# sandbox_host_has_nvidia
#   True when this host has an NVIDIA driver loaded (or MQSANDBOX_NV forces it).
sandbox_host_has_nvidia() {
    case "${MQSANDBOX_NV:-}" in
        0|no|off|false) return 1 ;;
        1|yes|on|true|force) return 0 ;;
    esac
    local _glob
    for _glob in "${SANDBOX_GPU_DEVICE_GLOBS[@]}"; do
        compgen -G "$_glob" >/dev/null 2>&1 && return 0
    done
    return 1
}

# sandbox_add_gpu_args
#   Populates GPU_ARGS with `--nv` when the host has a driver; leaves it empty
#   otherwise, so callers can always pass "${GPU_ARGS[@]}" to the runtime. Adds no
#   binds: the runtime's `--nv` handles the device nodes (see above).
sandbox_add_gpu_args() {
    GPU_ARGS=()
    sandbox_host_has_nvidia || return 0
    GPU_ARGS+=(--nv)
    return 0
}

# ---------------------------------------------------------------------------
# FUSE support (squashfuse / fusermount3 mounting squashfs images).
#   Two things stop a FUSE mount inside the container, and both are needed:
#     - the device: `--contain` gives a minimal /dev without /dev/fuse, so we
#       bind the host's node in (sandbox_add_fuse_binds).
#     - the privilege: the container process has an empty capability set, and
#       fusermount3's setuid bit is ignored (the image is mounted nosuid, and no
#       root is mapped), so mount(2) is EPERM. The in-container command is
#       therefore started via SANDBOX_INNER_LAUNCH, which execs it under
#       `unshare --user --map-current-user --mount --keep-caps`: a nested user
#       namespace owning a fresh mount namespace, with the capabilities made
#       ambient so they survive every later exec. libfuse then mounts directly
#       (FUSE is FS_USERNS_MOUNT), so plain `squashfuse IMG DIR` / `fusermount3
#       -u DIR` work from any shell in the session and the mount is visible to
#       the whole session (not just one `unshare -rm` subshell).
#   This grants nothing the sandbox did not already allow: any process inside it
#   can run `unshare -rm` itself. Capabilities in that namespace only apply to
#   inodes whose owner is mapped (just the user's own uid), and every mount
#   inherited from the container's namespace is MNT_LOCKED by the kernel — its
#   read-only flag cannot be cleared, it cannot be unmounted to reveal what it
#   covers (e.g. the ~/.ssh shadow), and it cannot be bind-copied without its
#   children. Network and PID namespaces are untouched.
#   Mounts made inside are private to the session (and to each queued job, which
#   gets its own container). MQSANDBOX_FUSE=0 turns both halves off; =1 forces
#   the bind even if /dev/fuse does not look usable here.
# ---------------------------------------------------------------------------

# sandbox_host_has_fuse
#   True when this host has a usable /dev/fuse (or MQSANDBOX_FUSE forces it).
sandbox_host_has_fuse() {
    case "${MQSANDBOX_FUSE:-}" in
        0|no|off|false) return 1 ;;
        1|yes|on|true|force) return 0 ;;
    esac
    [[ -c /dev/fuse && -r /dev/fuse && -w /dev/fuse ]]
}

# sandbox_add_fuse_binds
#   Appends a bind of /dev/fuse to BIND_ARGS when the host has one, and exports
#   MQSANDBOX_FUSE into the container so SANDBOX_INNER_LAUNCH knows whether to
#   set up the namespace.
sandbox_add_fuse_binds() {
    if sandbox_host_has_fuse; then
        BIND_ARGS+=(--bind /dev/fuse)
        ENV_ARGS+=(--env "MQSANDBOX_FUSE=1")
    else
        ENV_ARGS+=(--env "MQSANDBOX_FUSE=0")
    fi
    return 0
}

# The `bash -c` script both mqyolo and mqsandbox run inside the container, with
# the real command as "$@": source the shim bashrc, then exec the command —
# under the FUSE-capable namespace described above when /dev/fuse is present
# and the image's unshare supports it (probed first; otherwise plain exec, so a
# host without unprivileged user namespaces still launches).
# shellcheck disable=SC2016
SANDBOX_INNER_LAUNCH='[[ -f ~/.bashrc ]] && source ~/.bashrc 2>/dev/null
if [[ "${MQSANDBOX_FUSE:-0}" != 0 && -c /dev/fuse ]] && _u=(unshare --user --map-current-user --mount --keep-caps) && "${_u[@]}" true 2>/dev/null; then
    exec "${_u[@]}" "$@"
fi
exec "$@"'

# sandbox_looks_like_pixi_cache_dir PATH
#   Heuristically decide whether PATH is a dedicated pixi/rattler cache dir,
#   mirroring mqlint's looks_like_pixi_cache_dir(). Used to gate the pixi
#   cache rw-bind below so we bind (and mkdir into existence) real pixi cache
#   dirs wherever they are, without blindly creating/binding an unrelated
#   directory that a misparsed config value happened to name.
sandbox_looks_like_pixi_cache_dir() {
    local _p="${1%/}"
    [[ -n "$_p" ]] || return 1
    local _base="${_p##*/}" _parent="${_p%/*}"
    _parent="${_parent##*/}"
    _base="${_base,,}"
    _parent="${_parent,,}"
    case "$_base" in
        *pixi*|*rattler*) return 0 ;;
    esac
    [[ "$_base" == "cache" && ( "$_parent" == "rattler" || "$_parent" == "pixi" ) ]]
}

# ---------------------------------------------------------------------------
# sandbox_build_binds CWD [RW_PATH...] [-- RO_PATH...]
#   Populates BIND_ARGS with the read-only system/HPC binds, the anti-exfiltration
#   deny-list (see SANDBOX_DENY_PATHS above), writable temp dirs, any extra
#   read-write paths, any extra read-only paths (those given after a `--`
#   separator), and finally CWD read-write (added LAST so it shadows any
#   read-only parent already bound).
# ---------------------------------------------------------------------------
sandbox_build_binds() {
    local cwd="$1"; shift
    # Remaining args are rw paths, then (after an optional `--`) ro paths.
    local -a rw_paths=() ro_paths=()
    local _seen_sep=0 _arg
    for _arg in "$@"; do
        if [[ "$_seen_sep" -eq 0 && "$_arg" == "--" ]]; then
            _seen_sep=1; continue
        fi
        if [[ "$_seen_sep" -eq 0 ]]; then rw_paths+=("$_arg"); else ro_paths+=("$_arg"); fi
    done

    # --- Read-only system/network config ---
    # Bind only the specific /etc files needed for DNS and TLS — do NOT bind the
    # host's entire /etc over the container's.  In Debian (the node:22 base) many
    # core commands (awk, which, editor, pager, ...) are symlinks that resolve
    # through the alternatives tree, e.g.
    #     /usr/bin/awk -> /etc/alternatives/awk -> /usr/bin/mawk
    # A blanket "--bind /etc:/etc:ro" replaces the container's /etc/alternatives
    # with the host's, whose targets don't exist inside the container, so those
    # symlinks dangle and the commands appear "not found".  Binding individual
    # files leaves the container's /etc/alternatives intact.
    local _etc
    for _etc in /etc/resolv.conf /etc/hosts /etc/nsswitch.conf /etc/localtime \
                /etc/ssl /etc/pki /etc/ca-certificates; do
        [[ -e "$_etc" ]] && BIND_ARGS+=(--bind "${_etc}:${_etc}:ro")
    done

    # --- /etc/passwd and /etc/group with the calling user injected ---
    # Do NOT bind the host's /etc/passwd / /etc/group verbatim: on this HPC the
    # login user is resolved via LDAP/SSSD and is NOT in the host's *local*
    # /etc/passwd. Under --contain the container can't reach SSSD, so binding the
    # host file leaves the user with no passwd entry — `whoami`/`id -un`/getpwuid
    # then fail, which silently breaks tools that depend on them (e.g. mqwait, which
    # builds `qstat -f -u $(whoami)` and otherwise loops forever on the failure).
    # Build merged files = host entries + the caller's getent entry (getent queries
    # the host's full NSS, including SSSD), and bind those instead. Appended only if
    # the uid/gid is not already present, so non-LDAP hosts don't get duplicates.
    local _uid _gid _uname _pw_line _gr_line _pw_file _gr_file
    _uid="$(id -u)"; _gid="$(id -g)"; _uname="${USER:-${LOGNAME:-user}}"
    mkdir -p "$CONTAINER_HOME"
    _pw_file="${CONTAINER_HOME}/sandbox_passwd"
    _gr_file="${CONTAINER_HOME}/sandbox_group"
    { [[ -r /etc/passwd ]] && cat /etc/passwd; } > "$_pw_file" 2>/dev/null || : > "$_pw_file"
    { [[ -r /etc/group ]]  && cat /etc/group;  } > "$_gr_file" 2>/dev/null || : > "$_gr_file"
    if ! grep -q "^[^:]*:[^:]*:${_uid}:" "$_pw_file"; then
        _pw_line="$(getent passwd "$_uid" 2>/dev/null || true)"
        [[ -z "$_pw_line" ]] && _pw_line="${_uname}:x:${_uid}:${_gid}:${_uname}:${HOME:-/container_home}:/bin/bash"
        printf '%s\n' "$_pw_line" >> "$_pw_file"
    fi
    if ! grep -q "^[^:]*:[^:]*:${_gid}:" "$_gr_file"; then
        _gr_line="$(getent group "$_gid" 2>/dev/null || true)"
        [[ -z "$_gr_line" ]] && _gr_line="${_uname}:x:${_gid}:"
        printf '%s\n' "$_gr_line" >> "$_gr_file"
    fi
    BIND_ARGS+=(--bind "${_pw_file}:/etc/passwd:ro" --bind "${_gr_file}:/etc/group:ro")
    # The backing files live under CONTAINER_HOME, which is bound rw as
    # /container_home — so the same inode is reachable via a writable path and the
    # :ro /etc/passwd bind above would otherwise be mutable through it. Re-bind the
    # files ro at their own /container_home location (later binds win) so no
    # writable path reaches them and the read-only guarantee actually holds.
    BIND_ARGS+=(--bind "${_pw_file}:/container_home/${_pw_file#"$CONTAINER_HOME"/}:ro" \
                --bind "${_gr_file}:/container_home/${_gr_file#"$CONTAINER_HOME"/}:ro")
    # /etc/resolv.conf may be a symlink (e.g. systemd-resolved); bind the real
    # target so DNS works inside the container.
    local _resolv_real
    _resolv_real="$(realpath /etc/resolv.conf 2>/dev/null || true)"
    if [[ -n "$_resolv_real" && "$_resolv_real" != /etc/resolv.conf && -f "$_resolv_real" ]]; then
        BIND_ARGS+=(--bind "${_resolv_real}:${_resolv_real}:ro")
    fi

    # Common HPC data mounts — bind read-only so their (possibly non-mountpoint)
    # parent directories are visible inside the container.
    local dir _dir_real
    for dir in "${SANDBOX_WHOLESALE_BIND_DIRS[@]}"; do
        sandbox_path_denied "$dir" && continue
        # A symlinked top-level dir may resolve INTO a denied tree/mount even though
        # its literal path is not denied — e.g. on a workstation /work is a symlink
        # to an sshfs mount (/work -> /mnt/<sshfs>/.../work). Binding it would expose
        # that remote data at /work. Deny by the resolved target too, so we never
        # bind the sensitive tree in at the literal path. (Explicit --ro-paths /
        # --rw-paths are handled separately below and are still allowed to opt in.)
        _dir_real="$(realpath "$dir" 2>/dev/null || true)"
        [[ -n "$_dir_real" ]] && sandbox_path_denied "$_dir_real" && continue
        [[ -d "$dir" ]] && BIND_ARGS+=(--bind "${dir}:${dir}:ro")
    done

    # Bind EVERY real mountpoint from /proc/mounts read-only at its own path.
    #
    # This is essential, not just belt-and-braces: Apptainer's "--bind /mnt:ro"
    # does NOT propagate read-only to nested mounts. On this HPC /mnt/hpccs01 (and
    # similar) are separate lustre filesystems, so a bare "/mnt:ro" leaves the
    # entire home/work tree WRITABLE inside the container. Each filesystem must be
    # bound ro at its own mountpoint for the read-only guarantee to actually hold.
    # Writable paths (/tmp, --rw-paths, CWD) are bound AFTER these and win.
    local SKIP_PATTERN='^/(sys|proc|dev|run|boot|usr|lib|lib64|bin|sbin|opt|etc)(/|$)'
    local _ mountpoint fstype _rest
    while read -r _ mountpoint fstype _rest; do
        case "$fstype" in
            sysfs|proc|devtmpfs|devpts|tmpfs|cgroup*|pstore|efivarfs|bpf|overlay|\
            fuse.lxcfs|fusectl|hugetlbfs|mqueue|debugfs|tracefs|securityfs|\
            configfs|squashfs|ramfs|rpc_pipefs|autofs)
                continue ;;
        esac
        [[ "$mountpoint" == "/" ]] && continue
        # /tmp and /var/tmp (and anything under them) stay writable — bound below.
        [[ "$mountpoint" == /tmp || "$mountpoint" == /tmp/* ]] && continue
        [[ "$mountpoint" == /var/tmp || "$mountpoint" == /var/tmp/* ]] && continue
        [[ "$mountpoint" =~ $SKIP_PATTERN ]] && continue
        # Never expose deny-listed mounts (e.g. a nested /work/microbiome lustre
        # filesystem), even though they are real mountpoints.
        sandbox_path_denied "$mountpoint" && continue
        [[ -d "$mountpoint" ]] && BIND_ARGS+=(--bind "${mountpoint}:${mountpoint}:ro")
    done < /proc/mounts

    # --- Enforce the deny-list for paths nested under a still-exposed parent ---
    # A denied dir nested under an ro-bound parent (e.g. /work/microbiome under the
    # wholesale ro-bound /work, or an sshfs /work/projects submount pulled in by
    # /work's recursive bind) would otherwise leak through that parent bind.
    # Shadow it with an empty dir (with the allowed sub-paths pre-created as
    # mountpoints), so only the explicitly allowed sub-paths bound below remain
    # visible. Top-level denied dirs (e.g. /scratch) are simply never bound above,
    # so under --contain they never appear and need no shadow. SANDBOX_DENY_MOUNTS
    # (discovered sshfs mounts) are shadowed here too — any nested caller
    # --ro-paths/--rw-paths under them are bound afterwards and re-appear on top.
    local _deny _shadow _allow
    for _deny in "${SANDBOX_DENY_PATHS[@]+"${SANDBOX_DENY_PATHS[@]}"}" \
                 "${SANDBOX_DENY_MOUNTS[@]+"${SANDBOX_DENY_MOUNTS[@]}"}"; do
        [[ "$_deny" == /*/* ]] || continue
        _shadow="${CONTAINER_HOME}/_denied${_deny//\//_}"
        mkdir -p "$_shadow"
        for _allow in "${SANDBOX_RO_ALLOW_PATHS[@]+"${SANDBOX_RO_ALLOW_PATHS[@]}"}"; do
            [[ "$_allow" == "$_deny"/* ]] && mkdir -p "${_shadow}/${_allow#"$_deny"/}"
        done
        BIND_ARGS+=(--bind "${_shadow}:${_deny}:ro")
    done
    # Re-bind the allowed read-only exceptions on top of the shadows.
    for _allow in "${SANDBOX_RO_ALLOW_PATHS[@]+"${SANDBOX_RO_ALLOW_PATHS[@]}"}"; do
        [[ -d "$_allow" ]] && BIND_ARGS+=(--bind "${_allow}:${_allow}:ro")
    done

    # --- Extra caller-specified read-only paths (e.g. mqyolo --ro-paths) ---
    # Bound AFTER the deny-list enforcement, so an explicit --ro-path can re-expose
    # a specific subdirectory of an otherwise-denied tree if the user opts in.
    # Expose each path at BOTH its symlink-resolved location and the literal path
    # the user gave: on this HPC /scratch is a symlink to /mnt/weka/scratch, and
    # that symlink does not exist inside the --contain'd container, so binding only
    # the resolved path would leave the data invisible at the /scratch/... path the
    # user actually asked for. The bind source must be the resolved real path.
    #
    # SECURITY: Deliberate opt-in to a denied path is allowed (--ro-paths is
    # explicit user intent). However, warn if the user's LITERAL path escapes the
    # deny list but the RESOLVED path falls into one - this indicates a symlink
    # that could silently bypass the user's security expectations.
    local _ro_path _ro_src _ro_dst
    for _ro_path in "${ro_paths[@]+"${ro_paths[@]}"}"; do
        _ro_src="$(realpath "$_ro_path" 2>/dev/null || echo "$_ro_path")"
        [[ -e "$_ro_src" ]] || continue
        # SECURITY CHECK: Warn if literal path is NOT denied but resolved path IS.
        # This catches symlink escapes where the user may not realize they're
        # exposing a denied path. Still bind it (user asked for it), but loudly.
        if ! sandbox_path_denied "$_ro_path" && sandbox_path_denied "$_ro_src"; then
            echo "WARNING: --ro-path '$_ro_path' is a symlink to denied path '$_ro_src'; binding it read-only anyway (explicit opt-in, not blocked)" >&2
        fi
        BIND_ARGS+=(--bind "${_ro_src}:${_ro_src}:ro")
        _ro_dst="$(realpath -s "$_ro_path" 2>/dev/null || echo "$_ro_path")"
        [[ "$_ro_dst" == /* && "$_ro_dst" != "$_ro_src" ]] && \
            BIND_ARGS+=(--bind "${_ro_src}:${_ro_dst}:ro")
    done

    # --- Writable temp dirs ---
    [[ -d /tmp ]]     && BIND_ARGS+=(--bind "/tmp:/tmp:rw")
    [[ -d /var/tmp ]] && BIND_ARGS+=(--bind "/var/tmp:/var/tmp:rw")

    # --- Extra caller-specified rw paths ---
    # Like the read-only paths above, expose each at both its symlink-resolved
    # location and the literal path the user gave (e.g. /scratch/... -> the real
    # /mnt/weka/scratch/...), since the /scratch symlink is absent in the container.
    #
    # SECURITY: Deliberate opt-in to a denied path is allowed (--rw-paths is
    # explicit user intent). However, warn if the user's LITERAL path escapes the
    # deny list but the RESOLVED path falls into one - this indicates a symlink
    # that could silently bypass the user's security expectations.
    local _rw_path _rw_src _rw_dst
    for _rw_path in "${rw_paths[@]+"${rw_paths[@]}"}"; do
        _rw_src="$(realpath "$_rw_path" 2>/dev/null || echo "$_rw_path")"
        [[ -e "$_rw_src" ]] || continue
        # SECURITY CHECK: Warn if literal path is NOT denied but resolved path IS.
        # This catches symlink escapes where the user may not realize they're
        # exposing a denied path. Still bind it (user asked for it), but loudly.
        if ! sandbox_path_denied "$_rw_path" && sandbox_path_denied "$_rw_src"; then
            echo "WARNING: --rw-path '$_rw_path' is a symlink to denied path '$_rw_src'; binding it read-write anyway (explicit opt-in, not blocked)" >&2
        fi
        BIND_ARGS+=(--bind "${_rw_src}:${_rw_src}:rw")
        _rw_dst="$(realpath -s "$_rw_path" 2>/dev/null || echo "$_rw_path")"
        [[ "$_rw_dst" == /* && "$_rw_dst" != "$_rw_src" ]] && \
            BIND_ARGS+=(--bind "${_rw_src}:${_rw_dst}:rw")
    done

    # --- Writable current directory (added LAST to shadow any parent ro bind) ---
    BIND_ARGS+=(--bind "${cwd}:${cwd}:rw")

    # --- Cargo build cache (share target/ with the container) ---
    if [[ -f "${cwd}/Cargo.toml" && -d "${cwd}/target" ]]; then
        BIND_ARGS+=(--bind "${cwd}/target:${cwd}/target:rw")
    fi

    # --- Writable /pkg/cmr/{username}/pixi_dirs ---
    local _pixi_dirs="/pkg/cmr/${USER}/pixi_dirs"
    [[ -d "$_pixi_dirs" ]] && BIND_ARGS+=(--bind "${_pixi_dirs}:${_pixi_dirs}:rw")

    # --- Writable pixi/rattler cache dir ---
    # The pixi cache commonly points into shared storage on /pkg/cmr or /mnt/weka
    # (see mqlint), which is bound READ-ONLY above, so pixi can't populate its
    # cache. Bind the cache rw at its canonical path so `pixi install` / env
    # regeneration works. The path is forwarded as the original logical path
    # (sandbox_build_env); inside the container it resolves through the ro-bound
    # parent symlink onto this rw bind.
    #
    # The effective cache dir may come from PIXI_CACHE_DIR / RATTLER_CACHE_DIR, the
    # `cache.root` config key (which mqlint may steer users towards), or a per-kind
    # override (cache.<kind> config / PIXI_CACHE_*_DIR env vars). Any of these can
    # land under /pkg/cmr, which is bound READ-ONLY above, so collect them all and
    # rw-bind each. Every pixi probe is made non-fatal (|| true, and guarded from
    # pipefail) so a broken pixi config never aborts the sandbox launch under the
    # caller's `set -euo pipefail`.
    local _pixi_cache _pixi_cache_real
    local -a _pixi_cache_candidates=("${PIXI_CACHE_DIR:-}" "${RATTLER_CACHE_DIR:-}")

    # Per-kind cache env vars (e.g. PIXI_CACHE_CONDA_PACKAGES_DIR). Only the
    # PIXI_CACHE_<KIND>_DIR form is a documented per-kind override; there is no
    # RATTLER_ per-kind alias (RATTLER_CACHE_DIR is only the root alias, already
    # a candidate above), so scanning RATTLER_CACHE_*_DIR would bind dirs pixi
    # never uses.
    local _v
    for _v in "${!PIXI_CACHE_@}"; do
        case "$_v" in
            PIXI_CACHE_DIR) continue ;;   # root, already added
            *_DIR) _pixi_cache_candidates+=("${!_v}") ;;
        esac
    done

    # Ask pixi for the effective root cache dir and any per-kind cache config
    # paths. We parse the JSON with python3 (always present alongside pixi/conda
    # here; jq may not be) inside a single helper that also filters to real path
    # values — the `cache` table also holds non-path settings such as
    # `netfs-redirect = "auto"` which must not become bind targets — and expands
    # a leading ~ / env vars so `realpath` below never treats a stored "~" as a
    # relative path. Every probe is non-fatal (`|| true`, guarded from pipefail)
    # so a broken pixi config never aborts the sandbox launch under the caller's
    # `set -euo pipefail`.
    # Resolve pixi even when the deployed bin/ is not on the host PATH: mqyolo/
    # mqsandbox run by absolute path (or in a batch job) still ship pixi next to
    # the sandbox scripts (SCRIPT_DIR/pixi, staged by sandbox_stage_repo_tools).
    # Prefer that, then fall back to PATH.
    local _pixi_bin=""
    local _script_dir="${SANDBOX_SCRIPT_DIR:-${SCRIPT_DIR:-}}"
    if [[ -n "$_script_dir" && -x "${_script_dir}/pixi" ]]; then
        _pixi_bin="${_script_dir}/pixi"
    elif command -v pixi &>/dev/null; then
        _pixi_bin="pixi"
    fi

    if [[ -n "$_pixi_bin" ]] && command -v python3 &>/dev/null; then
        local _pixi_info_json _pixi_config_json _kind_path
        # Probe from the sandbox's target CWD, not the launcher's process cwd:
        # mqsandbox --cwd (and the container's --pwd) may point elsewhere, and a
        # project-local <CWD>/.pixi/config.toml only takes effect from that dir.
        # Run in a subshell so the function's own cwd is unchanged; if the cd
        # fails, fall back to probing in place.
        _pixi_info_json="$( { cd "$cwd" 2>/dev/null; "$_pixi_bin" info --json; } 2>/dev/null || true)"
        _pixi_config_json="$( { cd "$cwd" 2>/dev/null; "$_pixi_bin" config list --json; } 2>/dev/null || true)"
        while IFS= read -r _kind_path; do
            [[ -n "$_kind_path" ]] && _pixi_cache_candidates+=("$_kind_path")
        done < <(
            PIXI_INFO_JSON="$_pixi_info_json" PIXI_CONFIG_JSON="$_pixi_config_json" \
            python3 - <<'PY' 2>/dev/null || true
import json, os

# pixi's path syntax expands a leading ~ but treats environment-variable strings
# ($VAR/${VAR}) LITERALLY, so we must only expanduser — never expandvars — or we
# would bind a different directory than pixi actually writes to.
def expand(p):
    return os.path.expanduser(p)

out = []
info = os.environ.get("PIXI_INFO_JSON") or ""
cfg = os.environ.get("PIXI_CONFIG_JSON") or ""

try:
    d = json.loads(info) if info.strip() else {}
    root = d.get("cache_dir")
    # `cache_dir` from `pixi info` is already fully resolved by pixi.
    if isinstance(root, str) and root:
        out.append(root)
except Exception:
    pass

try:
    c = json.loads(cfg) if cfg.strip() else {}
    cache = c.get("cache") if isinstance(c, dict) else None
    if isinstance(cache, dict):
        for key, val in cache.items():
            if key == "root" or not isinstance(val, str):
                continue
            # Only real path values (leading / or ~), not settings like
            # netfs-redirect = "auto".
            if val.startswith("/") or val.startswith("~"):
                out.append(expand(val))
except Exception:
    pass

for p in out:
    print(p)
PY
        )
    fi

    # rw-bind any candidate that looks like a dedicated pixi/rattler cache dir
    # (sandbox_looks_like_pixi_cache_dir), regardless of which tree it's on —
    # a cache dir configured off /pkg/cmr or /mnt/weka (e.g. under /tmp or
    # /scratch) still needs to be writable for `pixi install`/env regeneration
    # to work, same as one on a read-only shared tree. Skipping non-cache-shaped
    # paths avoids mkdir'ing/binding an unrelated directory into existence just
    # because a config value happened to resolve there.
    for _pixi_cache in "${_pixi_cache_candidates[@]}"; do
        [[ -n "$_pixi_cache" ]] || continue
        _pixi_cache_real="$(realpath "$_pixi_cache" 2>/dev/null || echo "$_pixi_cache")"
        sandbox_looks_like_pixi_cache_dir "$_pixi_cache_real" || continue
        mkdir -p "$_pixi_cache_real" 2>/dev/null || true
        [[ -d "$_pixi_cache_real" ]] && BIND_ARGS+=(--bind "${_pixi_cache_real}:${_pixi_cache_real}:rw")
    done
}

# ---------------------------------------------------------------------------
# sandbox_dedupe_binds
#   Collapse --bind entries in BIND_ARGS that target the SAME destination,
#   keeping the LAST one. Apptainer otherwise warns "destination is already in
#   the mount point list" and ignores the later bind; keeping the last matches
#   the rest of this file's "later binds win" intent (rw CWD/--rw-paths are
#   appended after the ro parents they shadow). The common collision: the
#   non-sensitive /work folders re-exposed via mqyolo --ro-paths duplicate the
#   read-only-allow binds and the per-mountpoint /proc/mounts binds.
#
#   BIND_ARGS is always a flat sequence of (--bind SPEC) pairs (every append in
#   this file uses that form), so we walk it two elements at a time. SPEC is
#   "src", "src:dst" or "src:dst:opts"; the destination defaults to src.
# ---------------------------------------------------------------------------
sandbox_dedupe_binds() {
    local n=${#BIND_ARGS[@]}
    (( n == 0 )) && return 0
    local -a _out=()
    local -A _seen=()
    local i spec dst rest
    # Iterate pairs from the END so the LAST bind for each destination is kept.
    for (( i=n-2; i>=0; i-=2 )); do
        [[ "${BIND_ARGS[i]}" == "--bind" ]] || continue
        spec="${BIND_ARGS[i+1]}"
        rest="${spec#*:}"
        if [[ "$rest" == "$spec" ]]; then
            dst="$spec"            # "src" only → destination equals source
        else
            dst="${rest%%:*}"      # "src:dst[:opts]" → destination field
        fi
        [[ -n "${_seen[$dst]:-}" ]] && continue
        _seen[$dst]=1
        _out=("--bind" "$spec" "${_out[@]+"${_out[@]}"}")
    done
    BIND_ARGS=("${_out[@]+"${_out[@]}"}")
}

# ---------------------------------------------------------------------------
# sandbox_home_shadow_dir REL [OPT_IN_PATH...]
#   Shadow ${HOME}/REL with an empty directory bound over its REAL path, so the
#   in-container tool cannot read it even through the read-only home bind. Used
#   for credential directories, which are readable-but-fatal: the sandbox's whole
#   premise is that the AI is untrusted, and a readable credential is a key to
#   systems outside the sandbox that no filesystem constraint can contain.
#
#   Returns 0 if a shadow was added (the caller should NOT symlink REL into the
#   container home), 1 if REL does not exist or the caller opted it back in.
#   An OPT_IN_PATH at or under ${HOME}/REL (i.e. an explicit --ro-paths /
#   --rw-paths) suppresses the shadow: the caller asked for it deliberately, and
#   sandbox_build_binds has already bound it. That ordering matters — these binds
#   are appended AFTER the caller's, and sandbox_dedupe_binds keeps the last bind
#   per destination, so a shadow added here would otherwise silently override an
#   explicit opt-in.
#
#   The shadow is bound at the real path AND at every mount alias of it
#   (sandbox_mount_aliases). A bind covers one path, not the directory: on aqua
#   compute nodes lustre's /home subtree is mounted at /home as well as under
#   /mnt/hpccs01, so a shadow on /mnt/hpccs01/home/$USER/.ssh alone left the real
#   keys readable at /home/$USER/.ssh through the wholesale /home bind.
# ---------------------------------------------------------------------------
sandbox_home_shadow_dir() {
    local rel="$1"; shift
    local target="${HOME}/${rel}" real opt opt_real empty dst
    [[ -d "$target" ]] || return 1
    real="$(realpath "$target" 2>/dev/null || echo "$target")"
    for opt in "$@"; do
        [[ -n "$opt" ]] || continue
        opt_real="$(realpath -m "$opt" 2>/dev/null || echo "$opt")"
        [[ "$opt_real" == "$real" || "$opt_real" == "$real"/* ]] && return 1
    done
    empty="${CONTAINER_HOME}/_empty_$(tr / _ <<<"${rel#.}")"
    mkdir -p "$empty"
    BIND_ARGS+=(--bind "${empty}:${real}:ro")
    while IFS= read -r dst; do
        [[ -n "$dst" && "$dst" != "$real" && -d "$dst" ]] || continue
        BIND_ARGS+=(--bind "${empty}:${dst}:ro")
    done < <(sandbox_mount_aliases "$real")
    return 0
}

# ---------------------------------------------------------------------------
# sandbox_mount_aliases PATH [MOUNTINFO]
#   Print every other path at which the directory PATH (a realpath) is reachable
#   because its filesystem — or a subtree of it containing PATH — is mounted more
#   than once (MOUNTINFO defaults to $SANDBOX_MOUNTINFO, else /proc/self/mountinfo,
#   the override existing for tests; field 3 is the device,
#   4 the root of the mount within that filesystem, 5 the mountpoint). Symlink
#   aliases are not listed: they resolve to PATH and are covered by it.
#   Only aliases under a path that sandbox_build_binds exposes are useful, but
#   the rest are harmless: the caller skips any that do not exist on the host.
# ---------------------------------------------------------------------------
sandbox_mount_aliases() {
    local path="$1" mountinfo="${2:-${SANDBOX_MOUNTINFO:-/proc/self/mountinfo}}"
    [[ -r "$mountinfo" ]] || return 0
    awk -v path="$path" '
        function unesc(s,   out, i, c) {
            out = ""
            for (i = 1; i <= length(s); i++) {
                c = substr(s, i, 1)
                if (c == "\\" && substr(s, i + 1, 3) ~ /^[0-7][0-7][0-7]$/) {
                    out = out sprintf("%c", (substr(s, i + 1, 1) * 64) + (substr(s, i + 2, 1) * 8) + substr(s, i + 3, 1))
                    i += 3
                } else out = out c
            }
            return out
        }
        # "rest" of p below prefix pre ("" if equal, "/x/y" if under, -1 if not).
        function below(p, pre) {
            if (pre == "/") return (p == "/") ? "" : p
            if (p == pre) return ""
            if (substr(p, 1, length(pre) + 1) == pre "/") return substr(p, length(pre) + 1)
            return -1
        }
        { n++; dev[n] = $3; root[n] = unesc($4); mnt[n] = unesc($5) }
        END {
            best = 0; bestlen = -1
            for (i = 1; i <= n; i++) {
                r = below(path, mnt[i])
                if (r != -1 && length(mnt[i]) >= bestlen) { best = i; bestlen = length(mnt[i]) }
            }
            if (!best) exit
            rest = below(path, mnt[best])
            fspath = (root[best] == "/") ? rest : root[best] rest
            if (fspath == "") fspath = "/"
            for (i = 1; i <= n; i++) {
                if (dev[i] != dev[best]) continue
                r = below(fspath, root[i])
                if (r == -1) continue
                alias = (mnt[i] == "/") ? r : mnt[i] r
                if (alias == "") alias = "/"
                if (alias != path && !(alias in seen)) { seen[alias] = 1; print alias }
            }
        }' "$mountinfo"
}

# ---------------------------------------------------------------------------
# sandbox_home_dotfiles [OPT_IN_PATH...]
#   Populates the ephemeral home (CONTAINER_HOME must already be set) with:
#     - an empty dir shadowing ~/.ssh (so keys are not readable)
#     - an empty dir shadowing ~/.aws (so cloud credentials are not readable),
#       unless an OPT_IN_PATH re-exposes it
#     - rw binds of ~/.cargo (resolving symlinks into shared storage)
#     - rw binds of each ~/.cache entry (resolving symlinks)
#     - symlinks to every other ~/dotfile so tools pick up the user's config
#   Skips .claude / .claude.json (mqyolo handles those) and the entries above.
#   OPT_IN_PATHs are the caller's --ro-paths/--rw-paths (see
#   sandbox_home_shadow_dir); only ~/.aws honours them.
# ---------------------------------------------------------------------------
sandbox_home_dotfiles() {
    local -a _opt_ins=("$@")

    # --- Hide ~/.ssh completely (shadow with an empty dir) ---
    # Not opt-innable: nothing in the sandbox has a legitimate need for the
    # user's private keys, so there is no --ro-paths escape hatch for them.
    sandbox_home_shadow_dir .ssh || true

    # --- Hide ~/.aws by default (shadow with an empty dir) ---
    # ~/.aws is a credential store, not config: ~/.aws/sso/cache holds an SSO
    # access token that can be exchanged (sso:GetRoleCredentials) for role
    # credentials across every account the user is entitled to, and
    # ~/.aws/credentials holds long-lived keys outright. Exposing it read-only
    # still hands the in-container tool the caller's whole AWS identity, so it is
    # shadowed like ~/.ssh. For Bedrock-backed models, prefer a credential scoped
    # to model invocation (AWS_BEARER_TOKEN_BEDROCK, or an assume-role session
    # policy — see mqyolo --help). `--ro-paths ~/.aws` re-exposes it for callers
    # who accept that trade.
    local _shadowed_aws=0
    sandbox_home_shadow_dir .aws "${_opt_ins[@]+"${_opt_ins[@]}"}" && _shadowed_aws=1

    # --- Hide ~/.config/gh by default (shadow with an empty dir) ---
    # On a host without a keyring, `gh auth login` stores the GitHub token in
    # plain text in ~/.config/gh/hosts.yml. Created up front when missing: a
    # shadow can only be bound over a directory that exists at launch, so
    # otherwise a login made while a session is running would land in a
    # directory that session can read. Hand the sandbox a scoped token via
    # GH_TOKEN instead; `--ro-paths ~/.config/gh` re-exposes the real one.
    # ~/.config itself is linked through below, and its gh entry resolves to the
    # shadowed realpath.
    [[ -d "${HOME}/.config" && ! -e "${HOME}/.config/gh" ]] && \
        mkdir -m 700 "${HOME}/.config/gh" 2>/dev/null
    sandbox_home_shadow_dir .config/gh "${_opt_ins[@]+"${_opt_ins[@]}"}" || true

    # Bind CARGO_HOME (default ~/.cargo) rw so `cargo build`/`cargo test` can
    # download missing deps into the registry.
    #
    # On HPC ~/.cargo is commonly a symlink into shared storage, e.g.
    #     ~/.cargo -> /pkg/cmr/$USER/.cargo   (realpath /mnt/weka/pkg/...)
    # Inside the container /home, /pkg and /mnt are all bound READ-ONLY, so an rw
    # bind onto the *logical* path lands on the symlink and writes fall through to
    # the ro mount. Bind the real cargo dir rw at every path the container may
    # resolve it through — its realpath, and (if ~/.cargo is a symlink) the
    # symlink's literal target. CARGO_HOME itself stays the original logical path
    # (set in sandbox_build_env) so the registry-src paths recorded in target/
    # don't change and cargo isn't forced into a full rebuild.
    local _cargo_home _cargo_home_real _cargo_link
    _cargo_home="${CARGO_HOME:-${HOME}/.cargo}"
    _cargo_home_real="$(realpath "$_cargo_home" 2>/dev/null || true)"
    if [[ -n "$_cargo_home_real" && -d "$_cargo_home_real" ]]; then
        BIND_ARGS+=(--bind "${_cargo_home_real}:${_cargo_home_real}:rw")
        _cargo_link="$(readlink "$_cargo_home" 2>/dev/null || true)"
        if [[ -n "$_cargo_link" && "$_cargo_link" == /* && "$_cargo_link" != "$_cargo_home_real" ]]; then
            BIND_ARGS+=(--bind "${_cargo_home_real}:${_cargo_link}:rw")
        fi
    fi

    # Bind ~/.cache entries individually with canonical paths so that symlinked
    # subdirs (e.g. rattler -> /pkg/...) get their own rw bind and aren't left
    # pointing at the ro-bound parent filesystem.
    mkdir -p "${CONTAINER_HOME}/.cache"
    local _cache_item _cache_name _cache_target
    while IFS= read -r -d '' _cache_item; do
        _cache_name="${_cache_item##*/}"
        _cache_target="$(readlink -f "$_cache_item" 2>/dev/null || echo "$_cache_item")"
        [[ -d "$_cache_target" ]] || continue
        mkdir -p "${CONTAINER_HOME}/.cache/${_cache_name}"
        BIND_ARGS+=(--bind "${_cache_target}:/container_home/.cache/${_cache_name}:rw")
    done < <(find "${HOME}/.cache" -maxdepth 1 -mindepth 1 -print0 2>/dev/null)

    # Populate /container_home with symlinks to the real home so that ~ inside the
    # container resolves to the user's actual files.  .claude and .claude.json are
    # skipped because mqyolo handles them with writable bind mounts; .cache and
    # .ssh are handled above.
    local item name
    while IFS= read -r -d '' item; do
        name="${item##*/}"
        [[ "$name" == ".claude" || "$name" == ".claude.json" || "$name" == ".cache" || "$name" == ".ssh" || "$name" == ".npm" ]] && continue
        # Only skip .aws when it was actually shadowed above; when the caller
        # opted it back in the symlink must exist, or ~/.aws would be unreachable
        # at the container home and the AWS SDKs would not find the profile.
        [[ "$name" == ".aws" && "$_shadowed_aws" -eq 1 ]] && continue
        # Resolve through any intermediate symlinks (e.g. /pkg -> /mnt/weka/pkg)
        # so the target is a canonical /mnt/... path that is bound in.
        ln -sf "$(readlink -f "$item" 2>/dev/null || echo "$item")" "${CONTAINER_HOME}/${name}" 2>/dev/null || true
    done < <(find "${HOME}" -maxdepth 1 -mindepth 1 -print0 2>/dev/null)
}

# ---------------------------------------------------------------------------
# sandbox_stage_bedrock_credentials PROFILE DEST_DIR
#   Write a Bedrock-only ~/.aws into DEST_DIR: a `credentials` file holding just
#   PROFILE's static keys (copied from the real ~/.aws/credentials) and a `config`
#   holding just its region. Nothing else from ~/.aws is copied or bound, so the
#   SSO access token (~/.aws/sso/cache), the AWS CLI's role-credential cache
#   (~/.aws/cli/cache), every other profile and ~/.aws/saml2aws all stay
#   invisible: the in-container tool gets model access, not the caller's whole AWS
#   identity. That is the whole point of doing this rather than `--ro-paths ~/.aws`.
#
#   PROFILE must already hold STATIC keys (aws_access_key_id/aws_secret_access_key
#   [/aws_session_token]) — i.e. the profile `mqbedrock` tops up. An SSO-only
#   profile cannot work here: resolving one needs the SSO token and a writable
#   cache, neither of which the sandbox has.
#
#   Both files are written via a temp file + rename so a reader never sees a torn
#   file: the broker rewrites them underneath a live session after `mqbedrock`
#   mints new keys, and Claude Code re-resolves static keys periodically.
#
#   Returns 0 when credentials were written, 1 otherwise (no ~/.aws, no such
#   profile, no static keys, or no python3). The caller decides how loudly to
#   complain — mqyolo warns at launch, the broker warns after a refresh.
# ---------------------------------------------------------------------------
sandbox_stage_bedrock_credentials() {
    local profile="$1" dest="$2"
    [[ -n "$profile" && -n "$dest" ]] || return 1
    command -v python3 &>/dev/null || return 1
    mkdir -p "$dest" || return 1
    chmod 700 "$dest" 2>/dev/null || true
    python3 - "$profile" "$dest" "${HOME}/.aws" <<'PY'
import configparser, os, sys

profile, dest, awsdir = sys.argv[1], sys.argv[2], sys.argv[3]

# RawConfigParser: credential values are opaque (session tokens are long base64
# blobs) and must not go through interpolation.
def read(name):
    cp = configparser.RawConfigParser()
    try:
        cp.read(os.path.join(awsdir, name))
    except configparser.Error:
        return None
    return cp

# The credentials file names profiles bare; config prefixes them with "profile "
# (except "default"), so the section name differs between the two files.
def config_section(p):
    return p if p == "default" else "profile %s" % p

creds = read("credentials")
if creds is None or not creds.has_section(profile):
    sys.exit(1)
WANTED = ("aws_access_key_id", "aws_secret_access_key", "aws_session_token")
keys = {k: v for k, v in creds.items(profile) if k in WANTED}
if "aws_access_key_id" not in keys or "aws_secret_access_key" not in keys:
    sys.exit(1)   # SSO-only (or half-written) profile: nothing usable to stage

# Region is not a credential, but the SDKs need it on the profile they read.
region = ""
cfg = read("config")
if cfg is not None:
    for section in (config_section(profile), "default"):
        if cfg.has_section(section) and cfg.has_option(section, "region"):
            region = cfg.get(section, "region")
            break

def write(name, text):
    path = os.path.join(dest, name)
    tmp = path + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(text)
    os.replace(tmp, path)   # atomic: a live session may be reading this

write("credentials",
      "[%s]\n" % profile + "".join("%s = %s\n" % (k, keys[k]) for k in sorted(keys)))
write("config",
      "[%s]\n" % config_section(profile) + ("region = %s\n" % region if region else ""))
PY
}

# ---------------------------------------------------------------------------
# Repo helper scripts that should be on PATH inside the sandbox. These ship with
# this repo (the same tree mqyolo runs from) so the in-container AI always has them
# and runs the version that ships with mqyolo, independent of any separately
# deployed copy under /work/microbiome/sw.
# ---------------------------------------------------------------------------
# snakemake_mqsub / snakemake_mqstat are the cluster submit/status helpers used by
# the snakemake "aqua" (and mqsub/lyra) profiles. Staging them here puts them on
# PATH inside the container so `snakemake --profile aqua` works there, running the
# version that ships with mqyolo (its `mqsub`/`qstat` calls go through the broker).
#
# pixi (the package manager) and mpixi (the CMR wrapper that opens a pixi shell for
# a centrally maintained tool env) are staged too so the in-container AI can build
# and run pixi environments. pixi is a large binary that ships only in the deployed
# bin/ (not the git checkout), so staging is existence-guarded (see
# sandbox_stage_repo_tools): when mqyolo runs from the deployed copy pixi is staged
# at high priority; from a dev checkout it is simply skipped and still resolves via
# the /work/microbiome/sw/hpc_scripts/bin entry that sandbox_build_env adds to PATH.
SANDBOX_REPO_TOOLS=(pixi_cmr_init.py snakemake_mqsub snakemake_mqstat pixi mqpixi)

# ---------------------------------------------------------------------------
# sandbox_stage_repo_tools TOOLS_DIR SCRIPT_DIR
#   Symlink each SANDBOX_REPO_TOOLS entry found in SCRIPT_DIR into TOOLS_DIR,
#   pointing at the canonical target (bound ro under /home|/mnt|/work) so it
#   resolves inside the container. mqyolo creates TOOLS_DIR under its ephemeral
#   home and adds it to the container PATH (SANDBOX_PATH_PREFIX), so the shim
#   ~/.bashrc keeps it ahead of the user's bashrc-prepended hpc_scripts bin dir.
# ---------------------------------------------------------------------------
sandbox_stage_repo_tools() {
    local tools_dir="$1" script_dir="$2" _t
    mkdir -p "$tools_dir"
    for _t in "${SANDBOX_REPO_TOOLS[@]}"; do
        [[ -e "${script_dir}/${_t}" ]] && \
            ln -sf "$(readlink -f "${script_dir}/${_t}")" "${tools_dir}/${_t}"
    done
    # Never let a skipped (missing) last entry become our exit status: the
    # `[[ -e ]] && ln` short-circuits to 1 when the file is absent, and under the
    # caller's `set -e` a non-zero return here aborts mqyolo before launch.
    return 0
}

# ---------------------------------------------------------------------------
# sandbox_bind_codex_home REAL_CODEX DEST_CODEX [GUIDANCE_FILE]
#   Bind the real Codex home read-write into the container so Codex config,
#   sessions and auth changes persist. When guidance is provided, bind that file
#   over DEST_CODEX/AGENTS.md inside the container without editing the real file.
# ---------------------------------------------------------------------------
sandbox_bind_codex_home() {
    local real="$1" dest="$2" guidance="${3:-}"

    [[ -n "$real" ]] || return 0
    mkdir -p "$real"
    BIND_ARGS+=(--bind "${real}:${dest}:rw")

    if [[ -n "$guidance" && -f "$guidance" ]]; then
        BIND_ARGS+=(--bind "${guidance}:${dest}/AGENTS.md:ro")
    fi
}

# ---------------------------------------------------------------------------
# sandbox_mirror_home_subdir REL [SKIP_NAME...]
#   Replace CONTAINER_HOME/REL — normally a symlink onto the real home's copy,
#   created by sandbox_home_dotfiles — with a REAL directory inside the ephemeral
#   home whose entries are symlinks to the real directory's entries (SKIP_NAMEs
#   omitted). The directory itself is then writable, and a bind can be mounted
#   *inside* it without the destination path resolving back through the symlink
#   onto the read-only real home. Entry targets are resolved with `readlink -f`,
#   like sandbox_home_dotfiles, so they land on the canonical (bound) paths.
#   Nested paths are mirrored one level at a time, e.g.
#       sandbox_mirror_home_subdir .local
#       sandbox_mirror_home_subdir .local/share opencode
#   CONTAINER_HOME must already exist (sandbox_make_home) and sandbox_home_dotfiles
#   should have run first, so the symlink being replaced is the one it created.
# ---------------------------------------------------------------------------
sandbox_mirror_home_subdir() {
    local rel="$1"; shift
    local src="${HOME}/${rel}" dest="${CONTAINER_HOME}/${rel}"
    # `rm -rf` on a symlink removes the link itself, never the real home behind it.
    rm -rf "$dest"
    mkdir -p "$dest"
    local item name skip skipped
    while IFS= read -r -d '' item; do
        name="${item##*/}"
        skipped=0
        for skip in "$@"; do
            [[ "$name" == "$skip" ]] && { skipped=1; break; }
        done
        (( skipped )) && continue
        ln -sf "$(readlink -f "$item" 2>/dev/null || echo "$item")" "${dest}/${name}" 2>/dev/null || true
    done < <(find "$src" -maxdepth 1 -mindepth 1 -print0 2>/dev/null)
    return 0
}

# ---------------------------------------------------------------------------
# sandbox_bind_opencode_home CONFIG_DIR DATA_DIR STATE_DIR CACHE_DIR [GUIDANCE_FILE]
#   opencode spreads itself across FOUR XDG directories, and creates all of them
#   unconditionally at startup (a recursive mkdir of each before it does anything
#   else — so a single unwritable one is a hard launch failure, e.g.
#   `EROFS: read-only file system, mkdir '/container_home/.local/state/opencode'`):
#     ~/.config/opencode        config plus the global rules file (AGENTS.md)
#     ~/.local/share/opencode   auth.json, session storage, log/, repos/
#     ~/.local/state/opencode   XDG_STATE_HOME — per-session/TUI state
#     ~/.cache/opencode         cache, plus the bin/ it downloads helpers into
#   The first three sit under parents that sandbox_home_dotfiles symlinks wholesale
#   onto the read-only real home, so opencode could neither start, log in, nor
#   persist a session. Mirror those parents into the ephemeral home
#   (sandbox_mirror_home_subdir) and bind the real opencode dirs read-write in
#   their place, so config/auth/sessions/state survive across mqyolo runs — the
#   same deal ~/.codex gets for codex. ~/.cache is already a real dir in the
#   ephemeral home, but sandbox_home_dotfiles only rw-binds the entries that exist
#   in the real ~/.cache when it runs, so bind ~/.cache/opencode here too rather
#   than leaving it ephemeral and re-downloading helpers every session.
#
#   When GUIDANCE_FILE is given it is bound read-only over the container's
#   ~/.config/opencode/AGENTS.md (opencode's global rules file), so the mqyolo
#   guidance reaches the tool without editing the user's real AGENTS.md.
#
#   The caller must also point XDG_CONFIG_HOME / XDG_DATA_HOME / XDG_STATE_HOME /
#   XDG_CACHE_HOME at the container home (see mqyolo), otherwise host XDG_* values
#   would send opencode outside these binds — in the worst case back onto the
#   read-only real home, which is the EROFS crash above.
# ---------------------------------------------------------------------------
sandbox_bind_opencode_home() {
    local config="$1" data="$2" state="$3" cache="$4" guidance="${5:-}"

    [[ -n "$config" && -n "$data" && -n "$state" && -n "$cache" ]] || return 0
    mkdir -p "$config" "$data" "$state" "$cache"

    # Turn ~/.config, ~/.local/share and ~/.local/state into real dirs of
    # symlinks, minus the opencode entries the binds below take over.
    sandbox_mirror_home_subdir .config opencode
    sandbox_mirror_home_subdir .local
    sandbox_mirror_home_subdir .local/share opencode
    sandbox_mirror_home_subdir .local/state opencode
    mkdir -p "${CONTAINER_HOME}/.config/opencode" \
             "${CONTAINER_HOME}/.local/share/opencode" \
             "${CONTAINER_HOME}/.local/state/opencode" \
             "${CONTAINER_HOME}/.cache/opencode"

    BIND_ARGS+=(--bind "${config}:/container_home/.config/opencode:rw" \
                --bind "${data}:/container_home/.local/share/opencode:rw" \
                --bind "${state}:/container_home/.local/state/opencode:rw" \
                --bind "${cache}:/container_home/.cache/opencode:rw")

    if [[ -n "$guidance" && -f "$guidance" ]]; then
        BIND_ARGS+=(--bind "${guidance}:/container_home/.config/opencode/AGENTS.md:ro")
    fi
    return 0
}

# ---------------------------------------------------------------------------
# sandbox_write_shim_bashrc DEST_BASHRC REAL_BASHRC SHIM_DIR [VAR=VALUE...]
#   Write DEST_BASHRC so a shell that sources it first runs the user's real
#   bashrc (if given/existing) and THEN puts SHIM_DIR first on PATH. This is how
#   the container-side mqsub stub keeps winning over the real hpc_scripts bin
#   dir, which the user's ~/.bashrc (and Claude Code's shell snapshot) prepend.
#   DEST is removed first because it is usually a symlink into the real home —
#   we must NOT write through it onto the user's actual bashrc.
#
#   Any trailing VAR=VALUE arguments are exported after the real bashrc too, for
#   variables that must survive it. An apptainer `--env` value is applied BEFORE
#   the shim sources the real bashrc, so a bashrc that exports the same variable
#   silently wins — re-asserting here is what makes the pin hold (see mqyolo's
#   opencode case, which pins XDG_CONFIG_HOME/XDG_DATA_HOME at the container home
#   so opencode cannot be redirected onto the read-only real home).
# ---------------------------------------------------------------------------
sandbox_write_shim_bashrc() {
    local dest="$1" real="$2" shim="$3"; shift 3
    local _kv
    rm -f "$dest"
    {
        [[ -n "$real" && -f "$real" ]] && printf 'source %q\n' "$real"
        printf 'export PATH=%q:"$PATH"\n' "$shim"
        for _kv in "$@"; do
            printf 'export %s=%q\n' "${_kv%%=*}" "${_kv#*=}"
        done
    } > "$dest"
}

# ---------------------------------------------------------------------------
# sandbox_build_env [PASSTHROUGH_VAR...]
#   Populates ENV_ARGS and CONTAINER_PATH. Always sets PATH, NODE_EXTRA_CA_CERTS
#   (if a CA bundle exists) and CARGO_HOME (if present). Any PASSTHROUGH_VAR
#   names that are set in the environment are forwarded with --env.
#   If SANDBOX_PATH_PREFIX is set, it is prepended to PATH (used for the broker
#   shim dir so the container-side mqsub stub shadows the real binary).
# ---------------------------------------------------------------------------
SANDBOX_CONTAINER_TOOL_DIRS=(/usr/local/bin /root/.local/bin)

sandbox_build_env() {
    local var
    for var in "$@"; do
        [[ -n "${!var:-}" ]] && ENV_ARGS+=(--env "${var}=${!var}")
    done
    # If a system CA bundle exists, tell Node.js to trust it — needed when a TLS
    # inspection proxy (e.g. IAClient) is in use and re-signs outbound HTTPS.
    [[ -f /etc/ssl/certs/ca-certificates.crt ]] && \
        ENV_ARGS+=(--env "NODE_EXTRA_CA_CERTS=/etc/ssl/certs/ca-certificates.crt")

    # Make a missing AWS credential fail FAST instead of hanging. The sandbox is
    # never on EC2, and this network BLACKHOLES the instance-metadata address
    # (169.254.169.254) rather than refusing connections to it — so an AWS SDK that
    # falls through to the metadata provider stalls there instead of erroring. That
    # is exactly how a Bedrock-backed Claude Code presents when ~/.aws is shadowed
    # and no credential was staged: it starts, accepts a prompt, and then answers
    # nothing, with no error even under --debug. Disabling the provider (and
    # capping it, for SDKs that ignore the disable flag) turns that silence into an
    # immediate credentials error. An explicit host value wins — apptainer forwards
    # the environment, so only fill these in when the caller has not set them.
    [[ -z "${AWS_EC2_METADATA_DISABLED:-}" ]] && \
        ENV_ARGS+=(--env "AWS_EC2_METADATA_DISABLED=true")
    [[ -z "${AWS_METADATA_SERVICE_TIMEOUT:-}" ]] && \
        ENV_ARGS+=(--env "AWS_METADATA_SERVICE_TIMEOUT=1")
    [[ -z "${AWS_METADATA_SERVICE_NUM_ATTEMPTS:-}" ]] && \
        ENV_ARGS+=(--env "AWS_METADATA_SERVICE_NUM_ATTEMPTS=1")
    # Point Cargo at the rw-bound logical host path (same inside and outside)
    local _cargo_home="${CARGO_HOME:-${HOME}/.cargo}"
    [[ -d "$_cargo_home" ]] && ENV_ARGS+=(--env "CARGO_HOME=${_cargo_home}")

    # Build PATH with the container-installed tool dirs first so host wrappers in
    # ~/bin or ~/.local/bin do not shadow the tools installed in the image. Codex's
    # installer defaults to $HOME/.local/bin during the image build; in %post that
    # is /root/.local/bin, so include it unconditionally (it only exists inside the
    # container, not necessarily on the host where this function runs).
    CONTAINER_PATH=""
    local _tool_dir
    for _tool_dir in "${SANDBOX_CONTAINER_TOOL_DIRS[@]}"; do
        case ":${SANDBOX_PATH_PREFIX:-}:" in
            *":${_tool_dir}:"*) ;;
            *) CONTAINER_PATH="${CONTAINER_PATH:+${CONTAINER_PATH}:}${_tool_dir}" ;;
        esac
    done
    CONTAINER_PATH="${CONTAINER_PATH:+${CONTAINER_PATH}:}/usr/bin:/bin"
    [[ -d "${HOME}/.local/bin" ]] && CONTAINER_PATH="${CONTAINER_PATH}:${HOME}/.local/bin"
    [[ -d "${HOME}/bin" ]]        && CONTAINER_PATH="${CONTAINER_PATH}:${HOME}/bin"
    # ~/.cargo/bin holds cargo/rustc/rust-analyzer (a rustup proxy). CARGO_HOME is
    # bound rw and ~/.rustup is readable, so tools resolved here work — but only if
    # the dir is on PATH. Needed for e.g. Claude Code's rust-analyzer LSP plugin,
    # which spawns `rust-analyzer` by bare name.
    local _cargo_bin="${CARGO_HOME:-${HOME}/.cargo}/bin"
    [[ -d "$_cargo_bin" ]] && CONTAINER_PATH="${CONTAINER_PATH}:${_cargo_bin}"
    [[ -d "/work/microbiome/sw/hpc_scripts/bin" ]] && CONTAINER_PATH="${CONTAINER_PATH}:/work/microbiome/sw/hpc_scripts/bin"
    # Prepend the broker shim dir (if any) so the container-side mqsub stub wins.
    [[ -n "${SANDBOX_PATH_PREFIX:-}" ]] && CONTAINER_PATH="${SANDBOX_PATH_PREFIX}:${CONTAINER_PATH}"
    ENV_ARGS+=(--env "PATH=${CONTAINER_PATH}")
}
