# Versioned tool directories.
#
# Each tool group (Node.js, the build tools, ...) is deployed into a directory named
# after a hash of what goes into it, and never modified afterwards. Running sandboxes
# have these directories bind-mounted, so a refresh must create a new directory instead
# of replacing the old one: a bind mount follows the directory, not its path.
#
#     <root>/locks/<group>-<key>.lock    empty; never deleted
#     <root>/<group>-<key>/              immutable once it has this name
#     <root>/resolved/<key>              cached list of artifacts for some JLLs
#     <root>/.staging-XXXX/              deployment in progress
#     <root>/.trash-XXXX/                deletion in progress
#
# Every claudebox holds a shared `flock` on the lock files of the versions it uses. The
# mtime of a lock file records when its version was last used.

using Base.Filesystem: File, JL_O_CREAT, JL_O_RDONLY, JL_O_RDWR
using SHA: sha256

# Bump this when a change to the code alters what gets deployed from the same inputs
const TOOL_LAYOUT_VERSION = 1

# Lists the artifacts that a version was deployed from, one path per line
const ARTIFACT_LIST = ".artifact_version"

const TOOL_VERSION_MAX_AGE_SECONDS = 14 * 24 * 60 * 60.0
const TOOL_LEFTOVER_MAX_AGE_SECONDS = 24 * 60 * 60.0

"""
    tool_version_key(inputs)

Name for the version of a tool group that is determined by the strings `inputs`.
"""
function tool_version_key(inputs)
    io = IOBuffer()
    for input in Iterators.flatten((("layout", string(TOOL_LAYOUT_VERSION)), inputs))
        # Include the length, so that different inputs cannot run together into the same data
        print(io, ncodeunits(input), ':', input)
    end
    return bytes2hex(sha256(take!(io)))[1:16]
end

"""
    cached_resolution(resolve, inputs, root)

Return the artifact paths from `resolve()`, or from an earlier call with the same strings
`inputs()`. Those must determine the result. As resolving may change them, for example by
creating a manifest, they are read again afterwards.
"""
function cached_resolution(resolve, inputs, root::AbstractString)
    cache_path() = joinpath(root, "resolved", tool_version_key(inputs()))
    path = cache_path()
    isfile(path) && return readlines(path)
    artifact_paths = resolve()
    path = cache_path()
    mkpath(dirname(path))
    write_private_file(path, join(artifact_paths, "\n"))
    return artifact_paths
end

const LOCK_SH = Cint(1)
const LOCK_EX = Cint(2)
const LOCK_NB = Cint(4)
const F_SETFD = Cint(2)

# Returns whether the lock was acquired, which is always the case without `LOCK_NB`
function flock(file::File, operation::Cint)
    while true
        ret = @ccall flock(fd(file)::RawFD, operation::Cint)::Cint
        ret == 0 && return true
        errno = Libc.errno()
        errno == Libc.EINTR && continue
        errno == Libc.EAGAIN && (operation & LOCK_NB) != 0 && return false
        throw(SystemError("flock", errno))
    end
end

tool_lock_path(root::AbstractString, name::AbstractString) = joinpath(root, "locks", "$name.lock")

# Read-only by default, since sandboxes inherit the descriptor. On NFS, an exclusive lock
# requires a writable one.
function open_tool_lock(root::AbstractString, name::AbstractString; writable::Bool=false)
    path = tool_lock_path(root, name)
    mkpath(dirname(path))
    return Base.Filesystem.open(path, (writable ? JL_O_RDWR : JL_O_RDONLY) | JL_O_CREAT, 0o644)
end

# Let child processes inherit the lock. The sandbox can outlive a claudebox that gets
# killed, and must then keep the lock on its own.
function set_inheritable(file::File)
    ret = @ccall fcntl(fd(file)::RawFD, F_SETFD::Cint; 0::Cint)::Cint
    systemerror("fcntl", ret == -1)
    return nothing
end

"""
    acquire_tool_version(deploy, root, group, key) -> (dir, lock)

Return the directory of the given version of a tool group, and a lock that keeps it from
being cleaned up until it is closed and all child processes started since have exited.

If the version does not exist yet, call `deploy(staging_dir)` to create its contents. It
must return the paths of the artifacts it used.
"""
function acquire_tool_version(deploy, root::AbstractString, group::AbstractString, key::AbstractString)
    name = "$group-$key"
    dir = joinpath(root, name)
    lock = open_tool_lock(root, name)
    try
        # Mark the version as used, and lock it, before checking whether it exists.
        # Otherwise a concurrent cleanup could delete it after the check.
        touch(tool_lock_path(root, name))
        flock(lock, LOCK_SH)
        set_inheritable(lock)
        isdir(dir) || deploy_tool_version(deploy, root, dir)
    catch
        close(lock)
        rethrow()
    end
    return dir, lock
end

function deploy_tool_version(deploy, root::AbstractString, dir::AbstractString)
    staging = mktempdir(root; prefix=".staging-", cleanup=false)
    try
        artifact_paths = deploy(staging)
        write(joinpath(staging, ARTIFACT_LIST), join(artifact_paths, "\n"))
        chmod(staging, 0o755)  # `mktempdir` makes it private
        try
            Base.rename(staging, dir)
        catch e
            # Another launch deployed the same version first, so use that one
            e isa Base.IOError && isdir(dir) || rethrow()
        end
    finally
        rm(staging; recursive=true, force=true)
    end
    return nothing
end

# The names of all deployed versions
function tool_versions(root::AbstractString)
    isdir(root) || return String[]
    return filter(readdir(root)) do name
        !startswith(name, ".") && name ∉ ("locks", "resolved") && isdir(joinpath(root, name))
    end
end

"""
    with_unused_tool_version(f, root, name) -> Bool

Call `f` while holding an exclusive lock on a version. If the version is in use, return
`false` without calling it.
"""
function with_unused_tool_version(f, root::AbstractString, name::AbstractString)
    lock = open_tool_lock(root, name; writable=true)
    try
        flock(lock, LOCK_EX | LOCK_NB) || return false
        f()
        return true
    finally
        close(lock)
    end
end

tool_versions_in_use(root::AbstractString) =
    filter(name -> !with_unused_tool_version(Returns(nothing), root, name), tool_versions(root))

# Must be called with the version locked. Returns the directory that remains to be
# deleted, which can be done after releasing the lock.
function trash_tool_version(root::AbstractString, name::AbstractString)
    trash = mktempdir(root; prefix=".trash-", cleanup=false)
    Base.rename(joinpath(root, name), joinpath(trash, name))
    return trash
end

"""
    remove_unused_tool_versions(should_remove, root)

Delete each version that is not in use and for which `should_remove(name)` is true.
"""
function remove_unused_tool_versions(should_remove, root::AbstractString)
    for name in tool_versions(root)
        # Check this first too, to avoid needlessly locking versions others may want
        should_remove(name) || continue
        trash = nothing
        with_unused_tool_version(root, name) do
            # It may have been used, or removed, before we got the lock
            if isdir(joinpath(root, name)) && should_remove(name)
                trash = trash_tool_version(root, name)
            end
        end
        isnothing(trash) || rm(trash; recursive=true, force=true)
    end
    return nothing
end

"""
    removal_frees_space(dir)

Whether deleting a version would free a meaningful amount of space. Its files are
hardlinked from the artifacts if possible, so that is only the case once one of those has
been garbage collected, or if they are on another filesystem and had to be copied.

Don't use link counts for this: two versions sharing files from a deleted artifact would
each make it look like the other's deletion is useless.
"""
function removal_frees_space(dir::AbstractString)
    artifact_list = joinpath(dir, ARTIFACT_LIST)
    artifact_paths = isfile(artifact_list) ? readlines(artifact_list) : String[]
    isempty(artifact_paths) && return true
    device = stat(dir).device
    return any(path -> !isdir(path) || stat(path).device != device, artifact_paths)
end

"""
    collect_old_tool_versions(root; max_age=TOOL_VERSION_MAX_AGE_SECONDS)

Delete versions that have not been used for `max_age` seconds, if that would free space,
and anything left behind by deployments and deletions that were interrupted. Also delete
cached resolutions of that age, whether or not they have been used.
"""
function collect_old_tool_versions(root::AbstractString; max_age::Real=TOOL_VERSION_MAX_AGE_SECONDS)
    remove_unused_tool_versions(root) do name
        # If the lock file is missing this is true at first, but then locking creates it, so
        # the version is kept for another `max_age`
        time() - mtime(tool_lock_path(root, name)) > max_age && removal_frees_space(joinpath(root, name))
    end
    for name in readdir(root)
        startswith(name, ".staging-") || startswith(name, ".trash-") || continue
        path = joinpath(root, name)
        # The mtime is 0 if another cleanup just deleted it
        if time() - mtime(path) > TOOL_LEFTOVER_MAX_AGE_SECONDS
            rm(path; recursive=true, force=true)
        end
    end
    resolved = joinpath(root, "resolved")
    for path in (isdir(resolved) ? readdir(resolved; join=true) : String[])
        time() - mtime(path) > max_age && rm(path; force=true)
    end
    return nothing
end
