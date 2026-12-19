module ClaudeBox

using Pkg
using Sandbox
using JLLPrefixes
using JLLPrefixes: flatten_artifact_paths
using BinaryBuilder2
using BinaryBuilder2: BinaryBuilderSources
using BinaryBuilderToolchains
using BinaryBuilderToolchains: HostToolsToolchain
using Scratch
using JSON
using HTTP
using FileWatching.Pidfile: mkpidlock
using REPL.Terminals: raw!, TTYTerminal

include("github_auth.jl")
using .GitHubAuth
include("tool_versions.jl")


# Terminal colors
const GREEN = "\033[32m"
const YELLOW = "\033[33m"
const RED = "\033[31m"
const BLUE = "\033[34m"
const CYAN = "\033[36m"
const RESET = "\033[0m"
const BOLD = "\033[1m"

# Constants
const TOOLS_SCRATCH_KEY = "claude_code_sandbox_tools"
# Separate from the above, in which older versions of ClaudeBox delete things
const TOOL_VERSIONS_SCRATCH_KEY = "claude_code_sandbox_tool_versions"
const CLAUDE_SCRATCH_KEY = "claude_code_sandbox_settings"
const JULIA_DEPOT_SCRATCH_KEY = "claude_code_sandbox_julia_depot"
const VERSION = "1.0.0"
const SANDBOX_GITHUB_AUTH_DIR = "/run/claudebox-github"
const SANDBOX_GITHUB_TOKEN_FILE = "$SANDBOX_GITHUB_AUTH_DIR/token"
const GITHUB_TOKEN_REFRESH_SKEW_SECONDS = 5 * 60
const GITHUB_TOKEN_REFRESH_INITIAL_RETRY_SECONDS = 5 * 60.0
const GITHUB_TOKEN_REFRESH_MAX_RETRY_SECONDS = 60 * 60.0

# Helper functions for colored output
cprintln(color, text) = println(color, text, RESET)

# Check if a path exists without following symlinks (useful for symlinks with
# absolute paths that only resolve inside the sandbox)
function lexists(path::AbstractString)
    return ispath(lstat(path))
end

"""
    git_worktree_gitdirs(work_dir)

When the workspace is a git worktree, its top-level `.git` is a file of the form
`gitdir: /path/to/mainrepo/.git/worktrees/<name>` rather than a directory. Git
needs that gitdir, and the main repository's `.git` that contains it, at their
original locations. Return the host paths to mount: the main `.git` for a worktree,
the gitdir for a submodule, or nothing if the workspace is neither.

The sandbox can write to the workspace, and so can make `.git` name any directory.
Only accept one that links back to this workspace, as git sets up, since a sandbox
cannot add that link to a directory it has no access to. With `--worktree-rw` it can
also write to the main `.git`, so do not trust `commondir` in there either: derive
the path from where git always puts worktrees.
"""
function git_worktree_gitdirs(work_dir::AbstractString)
    dotgit = joinpath(work_dir, ".git")
    isfile(dotgit) || return String[]
    try
        m = match(r"^gitdir:\s*(.+?)\s*$"m, read(dotgit, String))
        m === nothing && return String[]
        # `abspath` also resolves any `..`; strip the trailing slash that can leave
        gitdir = String(rstrip(abspath(joinpath(work_dir, m.captures[1])), '/'))
        isdir(gitdir) || return String[]

        # Compare resolved paths, so that symlinks cannot mislead the checks
        real_work_dir = realpath(work_dir)
        real_gitdir = realpath(gitdir)
        # Already available in the sandbox
        startswith(real_gitdir * "/", real_work_dir * "/") && return String[]

        is_worktree = git_backlink(joinpath(real_gitdir, "gitdir")) == joinpath(real_work_dir, ".git")
        if is_worktree && basename(dirname(real_gitdir)) == "worktrees"
            common = dirname(dirname(gitdir))
            real_common = dirname(dirname(real_gitdir))
            if realpath(common) == real_common && isfile(joinpath(real_common, "HEAD")) && isdir(joinpath(real_common, "objects"))
                return [common]
            end
        elseif submodule_worktree(real_gitdir) == real_work_dir
            return [gitdir]
        end
    catch e
        e isa Union{Base.IOError, SystemError} || rethrow()
    end
    cprintln(YELLOW, "⚠ Not mounting the git directory named in $dotgit, as it does not link back to this workspace. If this is a worktree that was moved, run `git worktree repair` in it. Git directories made with `--separate-git-dir` are not supported.")
    return String[]
end

# The `.git` file that a worktree's gitdir says it belongs to
function git_backlink(file::AbstractString)
    isfile(file) || return nothing
    path = abspath(joinpath(dirname(file), strip(read(file, String))))
    isdir(dirname(path)) || return nothing
    return joinpath(realpath(dirname(path)), basename(path))
end

# The workspace that a submodule's gitdir says it belongs to
function submodule_worktree(gitdir::AbstractString)
    # `git sparse-checkout` moves the setting to `config.worktree`
    for name in ("config", "config.worktree")
        config = joinpath(gitdir, name)
        isfile(config) || continue
        path = readchomp(ignorestatus(`git config --file $config --no-includes --get core.worktree`))
        isempty(path) && continue
        path = abspath(joinpath(gitdir, path))
        return isdir(path) ? String(rstrip(realpath(path), '/')) : nothing
    end
    return nothing
end

# Read a single value (e.g. "user.name") from the host's git config, letting git
# resolve its normal config hierarchy, so the sandbox can inherit the user's real
# git identity. Returns `nothing` when the key is unset or git is unavailable.
function host_git_config(key::AbstractString)
    value = try
        strip(read(`git config --get $key`, String))
    catch
        return nothing
    end
    return isempty(value) ? nothing : String(value)
end

mutable struct AppState
    tools_prefix::String
    tool_versions_prefix::String
    tool_locks::Vector{File}  # Keep the versions in use from being cleaned up
    claude_prefix::String
    julia_depot_prefix::String
    npm_dir::String
    # These are empty until set by `deploy_tools!`
    nodejs_dir::String
    gh_cli_dir::String
    build_tools_dir::String
    toolchain_dir::String
    juliaup_dir::String
    julia_dir::String
    claude_profile::Union{String, Nothing}
    claude_home_dir::String
    claude_json_path::String
    gemini_home_dir::String
    opencode_home_dir::String
    codex_home_dir::String
    local_dir::String  # For native claude/opencode installation at ~/.local
    work_dir::String
    claude_installed::Bool
    gemini_installed::Bool
    opencode_installed::Bool
    codex_installed::Bool
    github_token::String
    github_refresh_token::Union{String, Nothing}
    github_token_expires_at::Union{Float64, Nothing}
    claude_args::Vector{String}
    keep_bash::Bool
    claude_sandbox_dir::Union{String, Nothing}
    dangerous_github_auth::Bool
    use_gemini::Bool
    use_opencode::Bool
    use_codex::Bool
    preserve_path::Bool
    kvm::Bool
    worktree_rw::Bool
    no_github_auth::Bool
end

"""
    main(args=ARGS)

Main entry point for the ClaudeBox application.
"""
function monitor_stdin_for_interrupt(auth_task::Task)
    @async begin
        term = TTYTerminal("", stdin, stdout, stderr)
        raw_mode = raw!(term, true)
        try
            while !istaskdone(auth_task)
                b = read(stdin, 1)
                if b[1] == 0x03  # Ctrl+C
                    schedule(auth_task, InterruptException(), error=true)
                    break
                end
            end
        catch
            # Monitor task ended
        finally
            # Restore terminal settings
            raw!(term, raw_mode)
        end
    end
end

function (@main)(args::Vector{String})::Cint
    try
        return _main(args)
    catch e
        if e isa InterruptException
            cprintln(YELLOW, "\nSession interrupted.")
            return 0
        else
            cprintln(RED, "Error: $e")
            Base.display_error(stderr, e, catch_backtrace())
            return 1
        end
    end
end

function _main(args::Vector{String})::Cint
    # Parse command line arguments
    options = parse_args(args)

    if options["help"]
        print_help()
        return 0
    end

    if options["version"]
        println("ClaudeBox v$VERSION")
        return 0
    end

    # Verify KVM availability early so we can fail with a clear message
    if options["kvm"] && !ispath("/dev/kvm")
        cprintln(RED, "Error: --kvm requested, but host has no /dev/kvm (KVM module not loaded, or running in a VM without nested virtualization)")
        return 1
    end

    if options["no_github_auth"] && options["dangerous_github_auth"]
        cprintln(RED, "Error: --no-github-auth and --dangerous-github-auth cannot be used together")
        return 1
    end

    # Show banner
    print_banner()

    # Reset if requested
    if options["reset"]
        reset_tools()
    elseif options["reset_all"]
        reset_all()
    elseif options["reset_julia"]
        reset_julia()
    end

    # Initialize application state
    state = initialize_state(options["work_dir"], options["claude_args"], options["bash"], options["dangerous_github_auth"], options["gemini"], options["opencode"], options["codex"], options["preserve"], options["profile"], options["kvm"], options["worktree_rw"], options["no_github_auth"])

    # Handle GitHub authentication (enabled by default)
    if !options["no_github_auth"]
        # The refresh token stays on the host. Refreshing invalidates the token
        # other sessions are using until they reread the shared file, so only do
        # it when the saved token is expired, about to expire, or rejected.
        if has_fresh_github_token(state) && GitHubAuth.validate_token(state.github_token; silent=true)
            cprintln(GREEN, "✓ Using existing valid GitHub token")
            publish_saved_github_token!(state)
        elseif has_github_refresh_token(state)
            cprintln(YELLOW, "Refreshing GitHub token...")
            refresh_result = refresh_github_token_result!(state; verbose=true)
            if refresh_result.success
                cprintln(GREEN, "✓ GitHub token refreshed successfully")
            elseif !isempty(state.github_token) && GitHubAuth.validate_token(state.github_token; silent=true)
                cprintln(YELLOW, "⚠ Failed to refresh GitHub token ($(refresh_result.reason)); using existing valid token")
                publish_saved_github_token!(state)
            else
                cprintln(YELLOW, "Failed to refresh token ($(refresh_result.reason)), requesting new authentication...")
                state.github_token = ""
                state.github_refresh_token = nothing
                state.github_token_expires_at = nothing
            end
        elseif !isempty(state.github_token)
            if GitHubAuth.validate_token(state.github_token; silent=true)
                cprintln(GREEN, "✓ Using existing valid GitHub token")
                publish_saved_github_token!(state)
            else
                cprintln(YELLOW, "Existing GitHub token is invalid, requesting new authentication...")
                state.github_token = ""
                state.github_refresh_token = nothing
                state.github_token_expires_at = nothing
            end
        end

        # Authenticate if we don't have a valid token
        if isempty(state.github_token)
            println("\n🔐 $(BOLD)GitHub Authentication$(RESET)")
            println("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
            if state.dangerous_github_auth
                println("This will authorize DANGEROUS access to your GitHub account")
                println("including repository creation and broader permissions.")
                println("Use with caution!")
            else
                println("This will securely authorize access to your GitHub repositories")
                println("without requiring a full personal access token. The app will only")
                println("have access to repositories you explicitly grant permission to.")
            end
            println()
            println("To skip authentication, use --no-github-auth")
            println("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

            # Run authentication in a task so we can interrupt it
            auth_task = @task try
                token_response = GitHubAuth.authenticate(dangerous_mode=state.dangerous_github_auth)
                if GitHubAuth.validate_token(token_response.access_token)
                    with_github_token_lock(state) do
                        store_github_token_response!(state, token_response)
                    end
                    filename = state.dangerous_github_auth ? "github_tokens_dangerous.json" : "github_tokens.json"
                    token_path = joinpath(state.claude_prefix, filename)
                    cprintln(GREEN, "✓ GitHub authenticated and token saved")
                    cprintln(YELLOW, "\n⚠️  Warning: Your GitHub token has been persisted to disk.")
                    println("   Token location: $(token_path)")
                    println("   It will be automatically used in future sessions.")
                    println("   Use --reset-all to remove the stored token.")
                    println()
                else
                    cprintln(RED, "Failed to authenticate with GitHub")
                    return 1
                end
            catch e
                if isa(e, InterruptException)
                    cprintln(YELLOW, "\nGitHub authentication interrupted. Proceeding without GitHub access.")
                    println()
                elseif isa(e, HTTP.RequestError) && isa(e.error, InterruptException)
                    cprintln(YELLOW, "\nGitHub authentication interrupted. Proceeding without GitHub access.")
                    println()
                else
                    rethrow(e)
                end
            end

            # Start monitor and run authentication
            monitor_stdin_for_interrupt(auth_task)
            schedule(auth_task)
            wait(auth_task)
        end
    end

    # Setup environment
    setup_environment!(state)

    handle_claude_sandbox_repo!(state)

    # Keep a reference to the host refresh task while run_sandbox blocks.
    github_refresh_task = start_github_token_refresh_task!(state)

    # Create and run sandbox
    run_sandbox(state)

    cprintln(GREEN, "\nGoodbye!")
    return 0
end

function parse_args(args::Vector{String})
    options = Dict{String,Any}(
        "help" => false,
        "version" => false,
        "reset" => false,
        "reset_all" => false,
        "reset_julia" => false,
        "work_dir" => pwd(),
        "no_github_auth" => false,
        "dangerous_github_auth" => false,
        "bash" => false,
        "gemini" => false,
        "opencode" => false,
        "codex" => false,
        "preserve" => false,
        "kvm" => false,
        "worktree_rw" => false,
        "profile" => nothing,
        "claude_args" => String[]
    )

    i = 1
    while i <= length(args)
        arg = args[i]
        if arg in ["--help", "-h"]
            options["help"] = true
        elseif arg in ["--version", "-v"]
            options["version"] = true
        elseif arg == "--reset"
            options["reset"] = true
        elseif arg == "--reset-all"
            options["reset_all"] = true
        elseif arg == "--reset-julia"
            options["reset_julia"] = true
        elseif arg == "--no-github-auth"
            options["no_github_auth"] = true
        elseif arg == "--dangerous-github-auth"
            options["dangerous_github_auth"] = true
        elseif arg == "--bash"
            options["bash"] = true
        elseif arg == "--gemini"
            options["gemini"] = true
        elseif arg == "--opencode"
            options["opencode"] = true
        elseif arg == "--codex"
            options["codex"] = true
        elseif arg == "--preserve"
            options["preserve"] = true
        elseif arg == "--kvm"
            options["kvm"] = true
        elseif arg == "--worktree-rw"
            options["worktree_rw"] = true
        elseif arg == "--profile"
            if i < length(args)
                i += 1
                options["profile"] = validate_profile_name(args[i])
            else
                cprintln(RED, "Error: --profile requires an argument")
                exit(1)
            end
        elseif startswith(arg, "--profile=")
            options["profile"] = validate_profile_name(arg[length("--profile=")+1:end])
        elseif arg in ["--work-dir", "-w"]
            if i < length(args)
                i += 1
                dir = expanduser(args[i])
                if !isdir(dir)
                    cprintln(RED, "Error: Directory does not exist: $dir")
                    exit(1)
                end
                options["work_dir"] = abspath(dir)
            else
                cprintln(RED, "Error: --work-dir requires an argument")
                exit(1)
            end
        else
            # Collect unrecognized arguments to pass to claude
            push!(options["claude_args"], arg)
            # If this looks like a flag with a value, grab the next arg too
            if startswith(arg, "-") && i < length(args) && !startswith(args[i+1], "-")
                i += 1
                push!(options["claude_args"], args[i])
            end
        end
        i += 1
    end

    return options
end

function validate_profile_name(profile::AbstractString)
    if isempty(profile) || profile in (".", "..") || !occursin(r"^[A-Za-z0-9._-]+$", profile)
        cprintln(RED, "Error: --profile must contain only letters, numbers, '.', '_', or '-'")
        exit(1)
    end
    return profile
end

function print_banner()
    println()
    cprintln(CYAN, "╔════════════════════════════════════════════════╗")
    cprintln(CYAN, "║      🚀 Claude Sandbox Environment v$VERSION      ║")
    cprintln(CYAN, "╚════════════════════════════════════════════════╝")
    println()
end

function print_help()
    println("""
    ClaudeBox - Run claude-code in an isolated environment

    $(BOLD)USAGE:$(RESET)
        claudebox [OPTIONS]

    $(BOLD)OPTIONS:$(RESET)
        -h, --help          Show this help message
        -v, --version       Show version information
        -w, --work-dir DIR  Directory to mount as /workspace (default: current)
        --preserve          Mount directory at same path as parent instead of /workspace
        --profile NAME      Separate Claude Code login/settings under a named profile
        --reset             Reset tools (Node.js, npm, git, gh) but keep Claude settings.
                            Keeps tool versions that running sandboxes are using
        --reset-all         Reset everything including Claude settings
        --reset-julia       Reset Julia depot only (packages and registries)
        --no-github-auth    Skip GitHub authentication, and give the sandbox no
                            GitHub token even if one is saved
        --dangerous-github-auth  Use GitHub auth with broader permissions (repo creation, etc)
        --bash              Keep bash shell open after claude exits
        --kvm               Pass /dev/kvm through to the sandbox (enables
                            hardware virtualization: firecracker, QEMU-KVM,
                            rr inside guests)
        --worktree-rw       When the workspace is a git worktree, mount its
                            external gitdir (and the shared common dir)
                            read-write instead of read-only
        --gemini            Use gemini instead of claude
        --opencode          Use opencode instead of claude
        --codex             Use OpenAI codex instead of claude

    Unrecognized flags are passed through to the claude command.

    $(BOLD)EXAMPLES:$(RESET)
        # Run with current directory
        claudebox

        # Run with specific directory
        claudebox -w ~/my-project

        # Reset environment
        claudebox --reset

        # Pass arguments to claude
        claudebox --model claude-3-sonnet-20240229
        claudebox --continue

    $(BOLD)INSIDE THE SANDBOX:$(RESET)
        Your files are mounted at: /workspace (or preserved path with --preserve)
        Node.js is available at: /opt/nodejs/bin/node
        NPM is available at: /opt/nodejs/bin/npm
        Git is available at: /opt/build_tools/bin/git
        GitHub CLI is available at: /opt/gh_cli/bin/gh
        GNU Make is available at: /opt/build_tools/bin/make
        ripgrep is available at: /opt/build_tools/bin/rg
        Python is available at: /opt/build_tools/bin/python3
        less is available at: /opt/build_tools/bin/less
        procps is available at: /opt/build_tools/bin/ps
        curl is available at: /opt/build_tools/bin/curl
        jq is available at: /opt/build_tools/bin/jq
        CMake is available at: /opt/build_tools/bin/cmake
        rr is available at: /opt/build_tools/bin/rr
        gdb is available at: /opt/build_tools/bin/gdb
        LLD is available at: /opt/build_tools/tools/ld.lld
        juliaup is available at: /opt/juliaup/bin/juliaup
        BB2 Toolchain (GCC, Binutils, etc.) is available at: /opt/bb-*
        Claude-code is automatically installed on first run
    """)
end

function initialize_state(work_dir::String, claude_args::Vector{String}=String[], keep_bash::Bool=false, dangerous_github_auth::Bool=false, use_gemini::Bool=false, use_opencode::Bool=false, use_codex::Bool=false, preserve_path::Bool=false, claude_profile::Union{String, Nothing}=nothing, kvm::Bool=false, worktree_rw::Bool=false, no_github_auth::Bool=false)::AppState
    if !isnothing(claude_profile)
        claude_profile = validate_profile_name(claude_profile)
    end

    tools_prefix = @get_scratch!(TOOLS_SCRATCH_KEY)
    tool_versions_prefix = @get_scratch!(TOOL_VERSIONS_SCRATCH_KEY)
    claude_prefix = @get_scratch!(CLAUDE_SCRATCH_KEY)
    julia_depot_prefix = @get_scratch!(JULIA_DEPOT_SCRATCH_KEY)

    npm_dir = joinpath(tools_prefix, "npm")
    julia_dir = joinpath(julia_depot_prefix, "depot")
    claude_profile_dir = isnothing(claude_profile) ? claude_prefix : joinpath(claude_prefix, "profiles", claude_profile)
    claude_home_dir = joinpath(claude_profile_dir, "claude_home")
    claude_json_path = joinpath(claude_profile_dir, "claude.json")
    gemini_home_dir = joinpath(claude_prefix, "gemini_home")
    opencode_home_dir = joinpath(claude_prefix, "opencode_home")
    codex_home_dir = joinpath(claude_prefix, "codex_home")
    local_dir = joinpath(claude_prefix, "local")  # For native claude/opencode at ~/.local

    # Ensure directories exist, otherwise the mount will fail
    for dir in (npm_dir, julia_dir, claude_home_dir, gemini_home_dir, opencode_home_dir, codex_home_dir, local_dir)
        mkpath(dir)
    end

    # Create bin subdirectory for native claude installation
    mkpath(joinpath(local_dir, "bin"))
    # Create bin subdirectory for native opencode installation
    mkpath(joinpath(opencode_home_dir, "bin"))

    # Check if claude, gemini, opencode, and codex are installed
    # Claude is installed natively to ~/.local/bin/claude (symlink to share/claude/versions/...)
    claude_bin = joinpath(local_dir, "bin", "claude")
    # Use lexists (lstat) instead of isfile (stat) because the native installer creates
    # a symlink with an absolute path that only resolves inside the sandbox
    claude_installed = lexists(claude_bin)

    gemini_bin = joinpath(npm_dir, "bin", "gemini")
    gemini_installed = isfile(gemini_bin)

    # Opencode is installed natively to ~/.opencode/bin/opencode
    opencode_bin = joinpath(opencode_home_dir, "bin", "opencode")
    opencode_installed = lexists(opencode_bin)

    # Codex is installed via npm to /opt/npm/bin/codex
    codex_bin = joinpath(npm_dir, "bin", "codex")
    codex_installed = isfile(codex_bin)

    # Load existing GitHub tokens if available. With --no-github-auth the saved
    # token must not be used for anything, so do not load it at all.
    tokens = if no_github_auth
        (access_token = "", refresh_token = nothing, expires_at = nothing)
    else
        load_github_tokens(claude_prefix, dangerous_github_auth)
    end

    return AppState(tools_prefix, tool_versions_prefix, File[], claude_prefix, julia_depot_prefix, npm_dir, "", "", "", "", "", julia_dir, claude_profile, claude_home_dir, claude_json_path, gemini_home_dir, opencode_home_dir, codex_home_dir, local_dir, work_dir, claude_installed, gemini_installed, opencode_installed, codex_installed, tokens.access_token, tokens.refresh_token, tokens.expires_at, claude_args, keep_bash, nothing, dangerous_github_auth, use_gemini, use_opencode, use_codex, preserve_path, kvm, worktree_rw, no_github_auth)
end

"""
    build_cli_command(state::AppState, extra_args::Vector{String}=String[]; use_full_path::Bool=false)

Build the CLI command based on the application state.
Returns a Cmd object that can be executed directly.
"""
function build_cli_command(state::AppState, extra_args::Vector{String}=String[]; use_full_path::Bool=false)
    # Determine which CLI to use
    cli_name = if state.use_codex
        "codex"
    elseif state.use_opencode
        "opencode"
    elseif state.use_gemini
        "gemini"
    else
        "claude"
    end

    # Build the executable path
    # - claude uses native install at ~/.local/bin
    # - opencode uses native install at ~/.opencode/bin
    # - gemini and codex use npm install at /opt/npm/bin
    cli_executable = if use_full_path
        if state.use_gemini || state.use_codex
            "/opt/npm/bin/$cli_name"
        elseif state.use_opencode
            "/root/.opencode/bin/$cli_name"
        else
            "/root/.local/bin/$cli_name"
        end
    else
        cli_name
    end

    # Combine all arguments
    all_args = vcat(state.claude_args, extra_args)

    # Build the command using Julia's command syntax
    if state.use_codex
        return `$cli_executable --dangerously-bypass-approvals-and-sandbox $all_args`
    elseif state.use_opencode
        # Opencode auto-approves in non-interactive mode, run as-is
        return `$cli_executable $all_args`
    elseif state.use_gemini
        # Always run gemini in yolo mode
        return `$cli_executable --yolo $all_args`
    else
        # Claude needs the permissions flag
        return `$cli_executable --dangerously-skip-permissions $all_args`
    end
end


function reset_tools()
    cprintln(YELLOW, "Resetting tools (keeping Claude settings)...")
    scratch_path = @get_scratch!(TOOLS_SCRATCH_KEY)
    if isdir(scratch_path)
        rm(scratch_path; recursive=true, force=true)
    end
    tool_versions_path = @get_scratch!(TOOL_VERSIONS_SCRATCH_KEY)
    remove_unused_tool_versions(Returns(true), tool_versions_path)
    rm(joinpath(tool_versions_path, "resolved"); recursive=true, force=true)
    kept = tool_versions(tool_versions_path)
    if !isempty(kept)
        cprintln(YELLOW, "  Kept tools that running sandboxes are using: $(join(kept, ", "))")
    end
    cprintln(GREEN, "✓ Tools reset complete")
    println()
end

function reset_all()
    cprintln(YELLOW, "Resetting everything (tools and Claude settings)...")
    if !isempty(tool_versions_in_use(@get_scratch!(TOOL_VERSIONS_SCRATCH_KEY)))
        cprintln(YELLOW, "⚠ Deleting the tools and settings of sandboxes that are still running. Restart them afterwards.")
    end
    clear_scratchspaces!(@__MODULE__)
    cprintln(GREEN, "✓ Full reset complete")
    println()
end

function reset_julia()
    cprintln(YELLOW, "Resetting Julia depot...")
    scratch_path = @get_scratch!(JULIA_DEPOT_SCRATCH_KEY)
    if isdir(scratch_path)
        rm(scratch_path; recursive=true, force=true)
    end
    cprintln(GREEN, "✓ Julia depot reset complete")
    println()
end

"""
    claude_sandbox_sync_cmd(clone_url, dir="/root/.claude_sandbox")

Command that clones `clone_url` into `dir`, or updates it if already cloned. Only
run this inside the sandbox: `dir` is writable there, and git runs hooks and other
commands configured in the repository.
"""
function claude_sandbox_sync_cmd(clone_url::String, dir::String="/root/.claude_sandbox")
    script = raw"""
    export GIT_TERMINAL_PROMPT=0
    cd "$2" || exit 1
    if [ -d .git ]; then
        # Older versions saved a token in the origin URL, and a credential helper
        git remote set-url origin "$1"
        git config --unset-all credential.helper
        exec git pull --quiet
    else
        exec git clone --quiet "$1" .
    fi
    """
    return `/bin/sh -c $script sh $clone_url $dir`
end

# Each auth mode has its own clone: sandboxes can write to it, including its `.git`, and
# a hook planted there by one with the standard token must not run in one with the
# dangerous token.
claude_sandbox_repo_dir(state::AppState) =
    joinpath(state.claude_prefix, state.dangerous_github_auth ? "claude_sandbox_repo_dangerous" : "claude_sandbox_repo")

function handle_claude_sandbox_repo!(state::AppState)
    repo_dir = claude_sandbox_repo_dir(state)

    # Syncing needs a token. Without one, use the last synced copy, if any.
    if isempty(state.github_token)
        state.claude_sandbox_dir = isdir(joinpath(repo_dir, ".git")) ? repo_dir : nothing
        return
    end

    cprintln(BLUE, "Checking for .claude_sandbox repository...")

    # Older versions could leave a copy of the token here
    rm(joinpath(state.claude_prefix, "git-credentials"); force=true)

    repo_info = GitHubAuth.check_claude_sandbox_repo(state.github_token)
    if isnothing(repo_info)
        state.claude_sandbox_dir = nothing
        return
    end

    cprintln(GREEN, "✓ Found .claude_sandbox repository for $(repo_info.username)")

    # Set this first, so that the directory is mounted for the sync
    state.claude_sandbox_dir = mkpath(repo_dir)

    cprintln(YELLOW, "  Syncing .claude_sandbox repository...")
    synced = try
        config = create_sandbox_config(state)
        Sandbox.with_executor() do exe
            success(run(exe, config, ignorestatus(claude_sandbox_sync_cmd(repo_info.clone_url))))
        end
    catch e
        e isa InterruptException && rethrow()
        cprintln(YELLOW, "  ⚠ $(sprint(showerror, e))")
        false
    end

    if synced
        cprintln(GREEN, "  ✓ Repository synced")
    elseif isempty(readdir(state.claude_sandbox_dir))
        cprintln(RED, "  ✗ Failed to clone repository")
        state.claude_sandbox_dir = nothing
    else
        cprintln(YELLOW, "  ⚠ Failed to update repository; using the existing copy")
    end
    return
end

# Directory holding the access token for the sandboxes to read. All sandboxes with
# the same auth mode share one, since GitHub invalidates the previous access token
# on refresh, but a sandbox must never see the other mode's token. Running
# sandboxes have this directory bind-mounted, so replace the file inside it, never
# the directory itself. (Older versions used a single `github_auth` directory under
# `tools_prefix` and may still mount all of it, so do not put anything there.)
github_auth_dir(state::AppState) =
    joinpath(state.claude_prefix, "github_auth", state.dangerous_github_auth ? "dangerous" : "standard")
github_token_file(state::AppState) = joinpath(github_auth_dir(state), "token")

# Whether this sandbox should be given the token file
has_sandbox_github_token(state::AppState) =
    !state.no_github_auth && !isempty(state.github_token) && isfile(github_token_file(state))

has_fresh_github_token(state::AppState) =
    !isempty(state.github_token) && !isnothing(state.github_token_expires_at) &&
    state.github_token_expires_at > time() + GITHUB_TOKEN_REFRESH_SKEW_SECONDS

"""
    with_github_token_lock(f, state::AppState)

Run `f` while holding the lock on the saved tokens for this auth mode. Refresh
tokens are single-use, so concurrent sessions must not refresh at the same time.
Not reentrant.
"""
function with_github_token_lock(f, state::AppState)
    mkpath(state.claude_prefix)
    lock_file = joinpath(state.claude_prefix, state.dangerous_github_auth ? "github_tokens_dangerous.lock" : "github_tokens.lock")
    # `stale_age` recovers the lock if its holder was killed
    return mkpidlock(f, lock_file; stale_age=15, poll_interval=1)
end

# Replace the in-memory tokens with the saved ones, which another session may have
# refreshed. Must be called with the token lock held.
function reload_github_tokens!(state::AppState)
    tokens = load_github_tokens(state.claude_prefix, state.dangerous_github_auth)
    if !isempty(tokens.access_token)
        state.github_token = tokens.access_token
        state.github_refresh_token = tokens.refresh_token
        state.github_token_expires_at = tokens.expires_at
    end
    return nothing
end

# Make the saved access token available to the sandboxes
function publish_saved_github_token!(state::AppState)
    with_github_token_lock(state) do
        reload_github_tokens!(state)
        write_sandbox_github_token(state)
    end
    return nothing
end

has_github_refresh_token(state::AppState) =
    !isnothing(state.github_refresh_token) && !isempty(something(state.github_refresh_token, ""))

function github_token_expires_at(expires_in::Union{Integer, Nothing})
    return isnothing(expires_in) ? nothing : time() + Float64(expires_in)
end

function store_github_token_response!(state::AppState, response::GitHubAuth.AccessTokenResponse)
    state.github_token = response.access_token
    state.github_refresh_token = response.refresh_token
    state.github_token_expires_at = github_token_expires_at(response.expires_in)
    save_github_tokens(
        state.claude_prefix,
        state.github_token,
        state.github_refresh_token,
        state.dangerous_github_auth;
        expires_at=state.github_token_expires_at)
    write_sandbox_github_token(state)
    return nothing
end

"""
    write_private_file(path::String, content::String)

Atomically replace `path` with `content`, readable only by the current user.
`mktemp` creates the file with mode 0600, so unlike a `write` followed by a
`chmod`, the content is never exposed to other users.
"""
function write_private_file(path::String, content::String)
    tmp, io = mktemp(dirname(path))
    try
        write(io, content)
    finally
        close(io)
    end
    mv(tmp, path; force=true)
    return nothing
end

function write_sandbox_github_token(state::AppState)
    # Other sessions may be using the file, so never remove it
    isempty(state.github_token) && return nothing
    token_file = github_token_file(state)
    mkpath(dirname(token_file))
    write_private_file(token_file, state.github_token)
    return nothing
end

"""
    refresh_github_token_result!(state::AppState; verbose=false, refresh=GitHubAuth.refresh_access_token_result)

Renew the access token. If another session has already done so, use its token:
refreshing again would invalidate it, and our own refresh token no longer works.
"""
function refresh_github_token_result!(state::AppState; verbose::Bool=false, refresh=GitHubAuth.refresh_access_token_result)
    no_refresh_token = (success = false, reason = "no GitHub refresh token is available", retryable = false)
    has_github_refresh_token(state) || return no_refresh_token

    return with_github_token_lock(state) do
        previous_token = state.github_token
        reload_github_tokens!(state)
        if state.github_token != previous_token && has_fresh_github_token(state)
            write_sandbox_github_token(state)
            return (success = true, reason = "", retryable = true)
        end
        has_github_refresh_token(state) || return no_refresh_token

        refresh_result = refresh(state.github_refresh_token; dangerous_mode=state.dangerous_github_auth)
        if isnothing(refresh_result.response)
            return (success = false, reason = refresh_result.reason, retryable = refresh_result.retryable)
        end

        store_github_token_response!(state, refresh_result.response)
        if verbose
            filename = state.dangerous_github_auth ? "github_tokens_dangerous.json" : "github_tokens.json"
            cprintln(CYAN, "   Token location: $(joinpath(state.claude_prefix, filename))")
        end
        return (success = true, reason = "", retryable = true)
    end
end

function refresh_github_token!(state::AppState; verbose::Bool=false)
    return refresh_github_token_result!(state; verbose).success
end

function seconds_until_github_token_refresh(state::AppState)
    if isnothing(state.github_token_expires_at)
        return 55 * 60.0
    end
    return max(state.github_token_expires_at - time() - GITHUB_TOKEN_REFRESH_SKEW_SECONDS, 1.0)
end

next_github_token_refresh_retry_delay(delay::Real) =
    min(Float64(delay) * 2, GITHUB_TOKEN_REFRESH_MAX_RETRY_SECONDS)

function start_github_token_refresh_task!(state::AppState)
    has_github_refresh_token(state) || return nothing

    return @async begin
        retry_delay = GITHUB_TOKEN_REFRESH_INITIAL_RETRY_SECONDS
        while has_github_refresh_token(state)
            sleep(seconds_until_github_token_refresh(state))
            refresh_result = refresh_github_token_result!(state)
            if refresh_result.success
                retry_delay = GITHUB_TOKEN_REFRESH_INITIAL_RETRY_SECONDS
            elseif refresh_result.retryable
                @warn "ClaudeBox: failed to refresh GitHub token; will retry with backoff" reason=refresh_result.reason retry_in_seconds=round(Int, retry_delay) token_file=github_token_file(state)
                sleep(retry_delay)
                retry_delay = next_github_token_refresh_retry_delay(retry_delay)
            else
                @warn "ClaudeBox: failed to refresh GitHub token; background refresh stopped" reason=refresh_result.reason token_file=github_token_file(state)
                break
            end
        end
    end
end

"""
    github_auth_helpers()

Scripts, by path in the build tools directory, that let `git` and `gh` authenticate. That
directory is shared by sandboxes of every auth mode, so they must not depend on the mode
and must work without a token.
"""
function github_auth_helpers()
    credential_helper = """
#!/bin/sh
# Git credential helper. Prefers the ClaudeBox-managed token refreshed by the
# host, falling back to the current environment and then the GitHub CLI.

case "\$1" in
    get)
        token=""
        if [ -s $SANDBOX_GITHUB_TOKEN_FILE ]; then
            token="\$(cat $SANDBOX_GITHUB_TOKEN_FILE 2>/dev/null)"
        fi
        if [ -z "\$token" ] && [ -n "\$GITHUB_TOKEN" ]; then
            token="\$GITHUB_TOKEN"
        fi
        if [ -z "\$token" ]; then
            token="\$(gh auth token 2>/dev/null)"
        fi
        echo "username=x-access-token"
        echo "password=\$token"
        ;;
    store|erase)
        # Ignore store and erase operations
        exit 0
        ;;
esac
"""

    gh_wrapper = """
#!/bin/sh
# Keep gh using the latest host-refreshed token.
if [ -s $SANDBOX_GITHUB_TOKEN_FILE ]; then
    token="\$(cat $SANDBOX_GITHUB_TOKEN_FILE 2>/dev/null)"
    if [ -n "\$token" ]; then
        export GITHUB_TOKEN="\$token"
        export GH_TOKEN="\$token"
    fi
fi
exec /opt/gh_cli/bin/gh "\$@"
"""

    return ["bin/git-credential-gh" => credential_helper, "bin/gh" => gh_wrapper]
end

function save_github_tokens(claude_prefix::String, access_token::String, refresh_token::Union{String, Nothing}=nothing, dangerous_mode::Bool=false; expires_at::Union{Real, Nothing}=nothing)
    # Use different files for normal vs dangerous mode
    filename = dangerous_mode ? "github_tokens_dangerous.json" : "github_tokens.json"
    token_file = joinpath(claude_prefix, filename)
    mkpath(claude_prefix)

    # Load existing tokens to preserve both sets
    all_tokens = Dict{String, Any}()
    for (fname, mode) in [("github_tokens.json", false), ("github_tokens_dangerous.json", true)]
        fpath = joinpath(claude_prefix, fname)
        if isfile(fpath)
            try
                existing = JSON.parsefile(fpath)
                all_tokens[mode ? "dangerous" : "normal"] = existing
            catch
                # Skip invalid files
            end
        end
    end

    # Update the appropriate token set
    key = dangerous_mode ? "dangerous" : "normal"
    all_tokens[key] = Dict(
        "access_token" => access_token,
        "refresh_token" => refresh_token,
        "expires_at" => expires_at
    )

    # Save to the appropriate file
    write_private_file(token_file, JSON.json(all_tokens[key]))
end

function load_github_tokens(claude_prefix::String, dangerous_mode::Bool=false)
    # Older versions saved these with umask-dependent permissions
    for fname in ("github_tokens.json", "github_tokens_dangerous.json")
        fpath = joinpath(claude_prefix, fname)
        if isfile(fpath) && (filemode(fpath) & 0o077) != 0
            chmod(fpath, 0o600)
        end
    end

    # Use different files for normal vs dangerous mode
    filename = dangerous_mode ? "github_tokens_dangerous.json" : "github_tokens.json"
    token_file = joinpath(claude_prefix, filename)

    if isfile(token_file)
        try
            tokens = JSON.parsefile(token_file)
            expires_at = get(tokens, "expires_at", nothing)
            return (
                access_token = get(tokens, "access_token", ""),
                refresh_token = get(tokens, "refresh_token", nothing),
                expires_at = expires_at isa Number ? Float64(expires_at) : nothing
            )
        catch
            # Invalid JSON file
            return (access_token = "", refresh_token = nothing, expires_at = nothing)
        end
    end

    return (access_token = "", refresh_token = nothing, expires_at = nothing)
end

"""
    tools_project_dir(tools_prefix, source=joinpath(dirname(@__DIR__), "tools"))

Return a writable copy of the project in `source`, to resolve the JLLs in. Pkg creates a
manifest there, and adds a `[sources]` entry to `Project.toml` for JLLs that are also
standard libraries (LLD_jll). The original must not be modified: it is read-only if Pkg
installed ClaudeBox, and tracked by git otherwise.

There is a copy for each location and content of the original, so that updating ClaudeBox
or changing the project resolves the JLLs again.
"""
function tools_project_dir(tools_prefix::AbstractString, source::AbstractString=joinpath(dirname(@__DIR__), "tools"))
    project_file = joinpath(source, "Project.toml")
    manifest_file = Base.project_file_manifest_path(project_file)
    files = isnothing(manifest_file) ? [project_file] : [project_file, manifest_file]
    contents = [x for file in files for x in (basename(file), read(file, String))]

    copies = mkpath(joinpath(tools_prefix, "tools_projects"))
    dir = joinpath(copies, tool_version_key([source; contents]))
    isdir(dir) && return dir

    # Rename it into place once complete, as another launch may be doing the same
    staging = mktempdir(copies; prefix=".staging-")
    for (name, content) in Iterators.partition(contents, 2)
        write(joinpath(staging, name), content)
    end
    try
        Base.rename(staging, dir)
    catch e
        e isa Base.IOError && isdir(dir) || rethrow()
    end
    return dir
end

jll_tools_key(artifact_paths, scripts) =
    tool_version_key(["artifacts"; sort(artifact_paths); "scripts"; [x for script in scripts for x in script]])

function deploy_jll_tools(dir::AbstractString, artifact_paths::Vector{String}, scripts)
    # If artifacts contain the same file, the first one wins, so use a fixed order
    artifact_paths = sort(artifact_paths)
    deploy_artifact_paths(dir, artifact_paths)
    for (name, content) in scripts
        path = joinpath(dir, name)
        mkpath(dirname(path))
        # An existing file may be a hardlink, so writing to it would modify the artifact
        rm(path; force=true)
        write(path, content)
        chmod(path, 0o755)
    end
    return artifact_paths
end

"""
    acquire_jll_tools!(state, group, description, jlls, platform; scripts=[])

Return a directory with the contents of the given JLLs, and of `scripts`, which are pairs
of a relative path and the content. Deploy it first if there is none for the versions in
`tools/Project.toml`.
"""
function acquire_jll_tools!(state::AppState, group::String, description::String, jlls::Vector{String}, platform; scripts=Pair{String,String}[])
    project_dir = tools_project_dir(state.tools_prefix)
    resolve() = flatten_artifact_paths(collect_artifact_paths(jlls; platform, project_dir))
    function resolve_inputs()
        project_file = joinpath(project_dir, "Project.toml")
        manifest_file = Base.project_file_manifest_path(project_file)
        manifest = isnothing(manifest_file) ? "" : read(manifest_file, String)
        # Standard libraries are resolved to the version for this version of Julia
        return [string(Base.VERSION), triplet(platform), join(jlls, ","), read(project_file, String), manifest]
    end
    # Resolving uses the network, even if everything is in the manifest, so avoid doing it
    # at every launch
    artifact_paths = cached_resolution(resolve, resolve_inputs, state.tool_versions_prefix)
    return acquire_tools!(state, group, description, jll_tools_key(artifact_paths, scripts)) do dir
        # Reinstall any that were garbage collected since
        all(isdir, artifact_paths) || resolve()
        deploy_jll_tools(dir, artifact_paths, scripts)
    end
end

function acquire_tools!(deploy, state::AppState, group::String, description::String, key::String)
    dir, lock = acquire_tool_version(state.tool_versions_prefix, group, key) do staging
        cprintln(YELLOW, "  Installing $description...")
        artifact_paths = deploy(staging)
        cprintln(GREEN, "  ✓ $description installed")
        return artifact_paths
    end
    push!(state.tool_locks, lock)
    return dir
end

# The sources that make up the BB2 toolchain, by the path to mount them at. Sorted, since
# the position of each is part of the name of its directory.
function toolchain_source_trees(env::Dict{String,String}=Dict{String,String}())
    source_trees = Dict{String,Vector{BinaryBuilderSources.AbstractSource}}()
    for spec in (bb2_target_spec(), bb2_i686_target_spec())
        env, source_trees = BinaryBuilder2.apply_toolchains(spec, env, source_trees)
    end
    return env, sort!(collect(source_trees); by=first)
end

# Strip leading slashes so that `joinpath()` works as expected, prefix with `idx` so that
# we can overlay multiple disparate folders onto eachother in the sandbox, without
# clobbering each directory on the host side.
toolchain_tree_dir(toolchain_dir, idx, prefix) = joinpath(toolchain_dir, string(idx, "-", lstrip(prefix, '/')))

# `BinaryBuilderSources.target` does not support a `GeneratedSource`
source_target(source::BinaryBuilderSources.AbstractSource) = BinaryBuilderSources.target(source)
source_target(source::BinaryBuilderSources.GeneratedSource) = source.ds.target

# This uses `spec_hash`, which covers the versions BB2 selected and the code generating its
# wrappers. `content_hash` would require calling `prepare` at every launch, which needs the
# network and can take a minute once BB2's copy of the registry is over an hour old.
# Leave out the state of that registry, since `prepare` updates it. New commits on a branch
# that BB2 takes a JLL from are not noticed until something else changes the key.
function toolchain_key(source_trees)
    registries = Pkg.Registry.RegistryInstance[]
    inputs = String[]
    for (idx, (prefix, sources)) in enumerate(source_trees)
        push!(inputs, string(idx), prefix, string(length(sources)))
        for source in sources
            push!(inputs, source_target(source), bytes2hex(BinaryBuilderSources.spec_hash(source; registries)))
        end
    end
    return tool_version_key(inputs)
end

function deploy_toolchain(dir::AbstractString, source_trees)
    artifact_paths = String[]
    for (idx, (prefix, sources)) in enumerate(source_trees)
        BinaryBuilderSources.prepare(sources)
        BinaryBuilderSources.deploy(sources, toolchain_tree_dir(dir, idx, prefix))
        for source in sources
            source isa BinaryBuilderSources.JLLSource && append!(artifact_paths, source.artifact_paths)
        end
    end
    return sort!(unique!(artifact_paths))
end

"""
    deploy_tools!(state::AppState)

Set the tool directories in `state` to ones containing the current versions, deploying
those that don't exist yet, and keep them in use until claudebox exits.
"""
function deploy_tools!(state::AppState)
    platform = Base.BinaryPlatforms.HostPlatform()
    delete!(platform.tags, "julia_version")
    target_platform = deepcopy(platform)
    target_platform["target_libc"] = "glibc"
    target_platform["target_arch"] = string(Base.BinaryPlatforms.arch(platform))

    state.nodejs_dir = acquire_jll_tools!(state, "nodejs", "Node.js v22", ["NodeJS_22_jll"], target_platform)
    state.gh_cli_dir = acquire_jll_tools!(state, "gh_cli", "GitHub CLI", ["gh_cli_jll"], target_platform)
    state.juliaup_dir = acquire_jll_tools!(state, "juliaup", "juliaup", ["juliaup_jll"], target_platform)

    # Git, Make, GCC and Binutils are provided by the BB2 toolchain
    build_tools_jlls = ["ripgrep_jll", "Python_jll", "less_jll", "procps_jll", "CURL_jll", "jq_jll", "CMake_jll", "rr_jll", "GDB_jll", "LLD_jll"]
    state.build_tools_dir = acquire_jll_tools!(state, "build_tools", "build tools", build_tools_jlls, platform; scripts=github_auth_helpers())

    _, source_trees = toolchain_source_trees()
    state.toolchain_dir = acquire_tools!(state, "toolchain", "BB2 toolchain", toolchain_key(source_trees)) do dir
        deploy_toolchain(dir, source_trees)
    end

    try
        collect_old_tool_versions(state.tool_versions_prefix)
    catch e
        e isa Union{Base.IOError, SystemError} || rethrow()
        cprintln(YELLOW, "  ⚠ Failed to clean up old tool versions: $(sprint(showerror, e))")
    end
    return nothing
end

function bb2_target_spec()
    # Create a basic build environment using BB2 approach
    host_platform = BinaryBuilderToolchains.BBHostPlatform()
    platform = BinaryBuilderToolchains.CrossPlatform(host_platform, host_platform)

    # Create BuildTargetSpec for the host
    return BinaryBuilder2.BuildTargetSpec(
        "bb2",
        platform,
        [BinaryBuilderToolchains.CToolchain(;lock_microarchitecture=false), HostToolsToolchain()],  # Use default CToolchain
        [],  # No additional dependencies
        [],  # No build-time dependencies
        Set([:host, :default])
    )
end

function bb2_i686_target_spec()
    host_platform = BinaryBuilderToolchains.BBHostPlatform()
    target_platform = Platform("i686", "linux")
    platform = BinaryBuilderToolchains.CrossPlatform(host_platform => target_platform)

    return BinaryBuilder2.BuildTargetSpec(
        "i686",
        platform,
        [BinaryBuilderToolchains.CToolchain(;lock_microarchitecture=false)],
        [],  # No additional dependencies
        [],  # No build-time dependencies
        Set{Symbol}()
    )
end

# Exists once the setup of the Julia depot has finished. It is next to the depot, so that
# `--reset-julia` deletes both.
julia_setup_marker(state::AppState) = joinpath(state.julia_depot_prefix, "setup_complete")

function setup_environment!(state::AppState)
    cprintln(BLUE, "Setting up environment...")

    # Create directories
    mkpath(joinpath(state.npm_dir, "bin"))
    mkpath(joinpath(state.npm_dir, "lib"))
    mkpath(joinpath(state.npm_dir, "cache"))
    mkpath(state.claude_home_dir)

    # Create claude.json file if it doesn't exist
    mkpath(dirname(state.claude_json_path))
    if !isfile(state.claude_json_path)
        write(state.claude_json_path, "{}")
    end

    # Create claude settings.json with sane defaults if it doesn't exist
    # By default, disable automatic transcript deletion (cf. https://github.com/anthropics/claude-code/issues/4172)
    claude_settings_path = joinpath(state.claude_home_dir, "settings.json")
    if !isfile(claude_settings_path)
        write(claude_settings_path, """{"cleanupPeriodDays": 99999}""")
    end


    # Create a global gitconfig with SSL settings and user info
    gitconfig_path = joinpath(state.tools_prefix, "gitconfig")
    host_name = host_git_config("user.name")
    host_email = host_git_config("user.email")
    if !isfile(gitconfig_path) || !isempty(state.github_token) || !isnothing(host_name) || !isnothing(host_email)
        # Get user info from GitHub if we have a token
        user_name = "Sandbox User"
        user_email = "sandbox@localhost"

        if !isempty(state.github_token)
            user_info = GitHubAuth.get_user_info(state.github_token)
            if !isnothing(user_info.name) && !isempty(user_info.name)
                user_name = user_info.name
            elseif !isnothing(user_info.login) && !isempty(user_info.login)
                user_name = user_info.login
            end

            if !isnothing(user_info.email) && !isempty(user_info.email)
                user_email = user_info.email
            elseif !isnothing(user_info.login) && !isempty(user_info.login)
                user_email = "$(user_info.login)@users.noreply.github.com"
            end
        end

        # Prefer the host's global git config identity over GitHub-derived values
        if !isnothing(host_name)
            user_name = host_name
        end
        if !isnothing(host_email)
            user_email = host_email
        end

        write(gitconfig_path, """
[http]
    sslCAInfo = /opt/bb2-tools/etc/certs/ca-certificates.crt
[user]
    name = $user_name
    email = $user_email
[credential]
    helper = /opt/build_tools/bin/git-credential-gh
[url "https://github.com/"]
    insteadOf = git@github.com:
[url "https://github.com/"]
    insteadOf = ssh://git@github.com/
""")
    end

    deploy_tools!(state)

    # Create sandbox config once for all initialization tasks
    config = nothing
    if !isfile(julia_setup_marker(state))
        config = create_sandbox_config(state)
        # Set up nightly as default and install General registry. This may be a depot that
        # is already in use, if the setup was interrupted or done by an older version.
        new_depot = !isfile(joinpath(state.julia_dir, "juliaup", "juliaup.json"))
        cprintln(YELLOW, "  Setting up Julia nightly and General registry...")

        success = Sandbox.with_executor() do exe
            try
                # First add nightly channel, which does nothing if it is already there
                run(exe, config, `/opt/juliaup/bin/juliaup add nightly`)

                # Then set it as default. In an existing depot there already is a default,
                # since adding the first channel sets it, and the user may have changed it.
                new_depot && run(exe, config, `/opt/juliaup/bin/juliaup default nightly`)

                # Install the General registry using nightly Julia
                run(exe, config, `/opt/juliaup/bin/julia +nightly -e "using Pkg; Pkg.Registry.add(\"General\")"`)

                touch(julia_setup_marker(state))

                cprintln(GREEN, "  ✓ Julia nightly and General registry installed")
                return true
            catch e
                cprintln(YELLOW, "  ⚠ Failed to set up Julia nightly or General registry")
                println("    Error: $e")
                println("    You can set it up manually in the sandbox:")
                println("    $(BOLD)juliaup add nightly$(RESET)")
                println("    $(BOLD)juliaup default nightly$(RESET)")
                println("    $(BOLD)julia +nightly -e \"using Pkg; Pkg.Registry.add(\\\"General\\\")\"$(RESET)")
                return false
            end
        end
    end

    # Check if claude is installed (native installation at ~/.local/bin/claude)
    claude_bin = joinpath(state.local_dir, "bin", "claude")
    # Use lexists (lstat) instead of isfile (stat) because the native installer creates
    # a symlink with an absolute path that only resolves inside the sandbox
    state.claude_installed = lexists(claude_bin)

    # Check if gemini is installed
    gemini_bin = joinpath(state.npm_dir, "bin", "gemini")
    state.gemini_installed = isfile(gemini_bin)

    # Check if opencode is installed (native installation at ~/.opencode/bin/opencode)
    opencode_bin = joinpath(state.opencode_home_dir, "bin", "opencode")
    state.opencode_installed = lexists(opencode_bin)

    # Check if codex is installed (npm installation at /opt/npm/bin/codex)
    codex_bin = joinpath(state.npm_dir, "bin", "codex")
    state.codex_installed = isfile(codex_bin)

    # Check and install CLIs if needed
    needs_claude = !state.claude_installed
    needs_gemini = !state.gemini_installed
    needs_opencode = !state.opencode_installed
    needs_codex = !state.codex_installed

    if !needs_claude && !needs_gemini && !needs_opencode && !needs_codex
        cprintln(GREEN, "✓ All CLIs are already installed")
    else
        # Create sandbox config if we haven't already
        if isnothing(config)
            config = create_sandbox_config(state)
        end

        # Install claude-code via native installer
        if needs_claude
            println()
            cprintln(YELLOW, "Installing claude-code (native)...")

            success = Sandbox.with_executor() do exe
                try
                    # Use the native installer script
                    run(exe, config, `/bin/sh -c "curl -fsSL https://claude.ai/install.sh | bash"`)

                    cprintln(GREEN, "✓ claude-code installed successfully!")
                    return true
                catch e
                    cprintln(RED, "✗ Failed to install claude-code automatically")
                    println("  Error: $e")
                    println("\n  You can try installing manually inside the sandbox:")
                    println("  $(BOLD)curl -fsSL https://claude.ai/install.sh | bash$(RESET)")
                    return false
                end
            end
            state.claude_installed = success
        end

        # Install gemini via npm
        if needs_gemini
            println()
            cprintln(YELLOW, "Installing gemini...")

            success = Sandbox.with_executor() do exe
                try
                    # Configure npm to reduce output
                    run(exe, config, `/bin/sh -c "echo 'fund=false\naudit=false\nprogress=false' > /opt/npm/.npmrc"`)

                    # Install gemini CLI with output
                    run(exe, config, `/opt/nodejs/bin/npm install -g @google/gemini-cli`)

                    cprintln(GREEN, "✓ gemini installed successfully!")
                    return true
                catch e
                    cprintln(RED, "✗ Failed to install gemini automatically")
                    println("  Error: $e")
                    println("\n  You can try installing manually inside the sandbox:")
                    println("  $(BOLD)npm install -g @google/gemini-cli$(RESET)")
                    return false
                end
            end
            state.gemini_installed = success
        end

        # Install opencode via native installer
        if needs_opencode
            println()
            cprintln(YELLOW, "Installing opencode (native)...")

            success = Sandbox.with_executor() do exe
                try
                    # Use the native installer script
                    run(exe, config, `/bin/sh -c "curl -fsSL https://opencode.ai/install | bash"`)

                    cprintln(GREEN, "✓ opencode installed successfully!")
                    return true
                catch e
                    cprintln(RED, "✗ Failed to install opencode automatically")
                    println("  Error: $e")
                    println("\n  You can try installing manually inside the sandbox:")
                    println("  $(BOLD)curl -fsSL https://opencode.ai/install | bash$(RESET)")
                    return false
                end
            end
            state.opencode_installed = success
        end

        # Install codex via npm
        if needs_codex
            println()
            cprintln(YELLOW, "Installing codex...")

            success = Sandbox.with_executor() do exe
                try
                    # Configure npm to reduce output
                    run(exe, config, `/bin/sh -c "echo 'fund=false\naudit=false\nprogress=false' > /opt/npm/.npmrc"`)

                    # Install codex CLI with output
                    run(exe, config, `/opt/nodejs/bin/npm install -g @openai/codex`)

                    cprintln(GREEN, "✓ codex installed successfully!")
                    return true
                catch e
                    cprintln(RED, "✗ Failed to install codex automatically")
                    println("  Error: $e")
                    println("\n  You can try installing manually inside the sandbox:")
                    println("  $(BOLD)npm install -g @openai/codex$(RESET)")
                    return false
                end
            end
            state.codex_installed = success
        end
    end

    println()
end

const SANDBOX_PATH = "/root/.local/bin:/root/.opencode/bin:/opt/npm/bin:/opt/nodejs/bin:/opt/build_tools/bin:/opt/gh_cli/bin:/opt/build_tools/tools:/opt/build_tools/libexec/git-core:/opt/bb2-x86_64-linux-gnu/wrappers:/opt/i686-i686-linux-gnu/wrappers:/opt/bb2-tools/wrappers:/opt/bb2-tools/bin:/opt/juliaup/bin:/usr/local/bin:/usr/local/sbin:/usr/bin:/usr/sbin:/bin:/sbin"

claude_project_history_dir(work_dir::AbstractString) =
    expanduser("~/.claude/projects/$(replace(work_dir, "/" => "-"))")

claude_project_mount_name(workspace_mount::AbstractString) =
    replace(workspace_mount, "/" => "-")

claude_project_mount_path(workspace_mount::AbstractString) =
    "/root/.claude/projects/$(claude_project_mount_name(workspace_mount))"

external_codex_dir() = expanduser("~/.codex")

codex_workspace_history_name(work_dir::AbstractString) =
    replace(work_dir, "/" => "-")

codex_workspace_history_dir(codex_root::AbstractString, work_dir::AbstractString) =
    joinpath(codex_root, "workspace_history", codex_workspace_history_name(work_dir))

function add_codex_workspace_history_mounts!(mounts::Dict{String, Sandbox.MountInfo}, codex_root::AbstractString, work_dir::AbstractString)
    workspace_history_dir = codex_workspace_history_dir(codex_root, work_dir)
    mkpath(workspace_history_dir)

    history_file = joinpath(workspace_history_dir, "history.jsonl")
    if !isfile(history_file)
        touch(history_file)
    end
    mounts["/root/.codex/history.jsonl"] = Sandbox.MountInfo(history_file, Sandbox.MountType.ReadWrite)

    for history_dirname in ("sessions", "shell_snapshots")
        host_path = joinpath(workspace_history_dir, history_dirname)
        mkpath(host_path)
        mounts["/root/.codex/$history_dirname"] = Sandbox.MountInfo(host_path, Sandbox.MountType.ReadWrite)
    end

    return workspace_history_dir
end

function create_sandbox_config(state::AppState; stdin=Base.devnull, stdout=Base.stdout, stderr=Base.stderr)::Sandbox.SandboxConfig
    if any(isempty, (state.nodejs_dir, state.gh_cli_dir, state.build_tools_dir, state.toolchain_dir, state.juliaup_dir))
        error("`deploy_tools!` must be called before `create_sandbox_config`")
    end

    # Get host platform for debian rootfs
    host_platform = Base.BinaryPlatforms.HostPlatform()

    # Determine workspace mount point
    workspace_mount = state.preserve_path ? state.work_dir : "/workspace"

    # Prepare mounts using MountInfo, following BinaryBuilder2 pattern
    mounts = Dict{String, Sandbox.MountInfo}(
        "/" => Sandbox.MountInfo(Sandbox.debian_rootfs(; platform=host_platform), Sandbox.MountType.Overlayed),
        "/opt/nodejs" => Sandbox.MountInfo(state.nodejs_dir, Sandbox.MountType.ReadOnly),
        "/opt/npm" => Sandbox.MountInfo(state.npm_dir, Sandbox.MountType.ReadWrite),
        "/opt/gh_cli" => Sandbox.MountInfo(state.gh_cli_dir, Sandbox.MountType.ReadOnly),
        "/opt/build_tools" => Sandbox.MountInfo(state.build_tools_dir, Sandbox.MountType.ReadOnly),
        "/opt/juliaup" => Sandbox.MountInfo(state.juliaup_dir, Sandbox.MountType.ReadOnly),
        workspace_mount => Sandbox.MountInfo(state.work_dir, Sandbox.MountType.ReadWrite),
        "/root/.claude" => Sandbox.MountInfo(state.claude_home_dir, Sandbox.MountType.ReadWrite),
        "/root/.claude.json" => Sandbox.MountInfo(state.claude_json_path, Sandbox.MountType.ReadWrite),
        "/root/.gemini" => Sandbox.MountInfo(state.gemini_home_dir, Sandbox.MountType.ReadWrite),
        "/root/.opencode" => Sandbox.MountInfo(state.opencode_home_dir, Sandbox.MountType.ReadWrite),
        "/root/.codex" => Sandbox.MountInfo(state.codex_home_dir, Sandbox.MountType.ReadWrite),
        "/root/.gitconfig" => Sandbox.MountInfo(joinpath(state.tools_prefix, "gitconfig"), Sandbox.MountType.ReadWrite),
        "/root/.julia" => Sandbox.MountInfo(state.julia_dir, Sandbox.MountType.ReadWrite),
        "/root/.local" => Sandbox.MountInfo(state.local_dir, Sandbox.MountType.ReadWrite)
    )

    # Pass /dev/kvm through to the sandbox if requested. The userns executor
    # bind-mounts the host device node, so guests get direct KVM access
    # (firecracker, QEMU-KVM, rr recording inside guests, etc.).
    if state.kvm
        if !ispath("/dev/kvm")
            error("--kvm requested, but host has no /dev/kvm (KVM module not loaded, or running in a VM without nested virtualization)")
        end
        mounts["/dev/kvm"] = Sandbox.MountInfo("/dev/kvm", Sandbox.MountType.ReadWrite)
    end

    # If the workspace is a git worktree, its `.git` file points at a gitdir (and
    # shared common dir) that live outside the workspace. Mount them at their
    # original host paths so git resolves the worktree inside the sandbox. They
    # are read-only by default (so the sandbox can read refs/objects but cannot
    # commit, fetch, or otherwise modify the shared repository); --worktree-rw
    # mounts them read-write instead.
    worktree_mount_type = state.worktree_rw ? Sandbox.MountType.ReadWrite : Sandbox.MountType.ReadOnly
    worktree_mount_desc = state.worktree_rw ? "read-write" : "read-only"
    for gitpath in git_worktree_gitdirs(state.work_dir)
        # Skip anything already covered by an existing (non-root) mount. The
        # root mount "/" is excluded: every mount is nested under it, so it would
        # spuriously "cover" every absolute path.
        covered = any(p -> p != "/" && (gitpath == p || startswith(gitpath, rstrip(p, '/') * "/")), keys(mounts))
        if !covered
            mounts[gitpath] = Sandbox.MountInfo(gitpath, worktree_mount_type)
            cprintln(CYAN, "📁 Mounting git worktree directory ($worktree_mount_desc): $gitpath")
        end
    end

    # Add claude_sandbox repository if available
    if !isnothing(state.claude_sandbox_dir) && isdir(state.claude_sandbox_dir)
        # Read-only without a token: otherwise the sandbox could plant a git hook
        # that a later one, which does have a token, would run when syncing.
        mount_type = isempty(state.github_token) ? Sandbox.MountType.ReadOnly : Sandbox.MountType.ReadWrite
        mounts["/root/.claude_sandbox"] = Sandbox.MountInfo(state.claude_sandbox_dir, mount_type)
    end

    # Bind-mount the host-refreshed GitHub token file into the sandbox. The
    # sandbox can read the current access token, but the refresh token remains
    # only in the host-side ClaudeBox settings.
    if has_sandbox_github_token(state)
        mounts[SANDBOX_GITHUB_AUTH_DIR] = Sandbox.MountInfo(github_auth_dir(state), Sandbox.MountType.ReadOnly)
    end

    # Map external .claude/projects directory for the current work_dir. This is
    # intentionally independent of --profile so Claude Code history remains
    # shared across work/personal profile splits.
    external_claude_projects = claude_project_history_dir(state.work_dir)

    if !isdir(external_claude_projects)
        mkpath(external_claude_projects)
    end
    # Convert the workspace mount to a project name (replace / with -)
    projects_mount_name = claude_project_mount_name(workspace_mount)
    projects_mount_path = claude_project_mount_path(workspace_mount)
    mkpath(joinpath(state.claude_home_dir, "projects", projects_mount_name))
    # Mount it to the corresponding location inside the sandbox
    mounts[projects_mount_path] = Sandbox.MountInfo(external_claude_projects, Sandbox.MountType.ReadWrite)
    cprintln(CYAN, "📁 Mounting external Claude project directory: $external_claude_projects")

    # Map external .gemini directory if it exists (overrides the sandbox gemini directory)
    # Only mount when actually using Gemini
    if state.use_gemini
        external_gemini_dir = expanduser("~/.gemini")
        if isdir(external_gemini_dir)
            mounts["/root/.gemini"] = Sandbox.MountInfo(external_gemini_dir, Sandbox.MountType.ReadWrite)
            cprintln(CYAN, "📁 Mounting external Gemini configuration: $external_gemini_dir")
        end
    end

    # Map external .opencode directory if it exists (overrides the sandbox opencode directory)
    # Only mount when actually using OpenCode
    if state.use_opencode
        external_opencode_dir = expanduser("~/.opencode")
        if isdir(external_opencode_dir)
            mounts["/root/.opencode"] = Sandbox.MountInfo(external_opencode_dir, Sandbox.MountType.ReadWrite)
            cprintln(CYAN, "📁 Mounting external OpenCode configuration: $external_opencode_dir")
        end
    end

    # Map external .codex directory if it exists (overrides the sandbox codex directory)
    # Only mount when actually using Codex
    if state.use_codex
        codex_root = state.codex_home_dir
        external_codex_config_dir = external_codex_dir()
        if isdir(external_codex_config_dir)
            codex_root = external_codex_config_dir
            mounts["/root/.codex"] = Sandbox.MountInfo(codex_root, Sandbox.MountType.ReadWrite)
            cprintln(CYAN, "📁 Mounting external Codex configuration: $codex_root")
        end

        codex_history_dir = add_codex_workspace_history_mounts!(mounts, codex_root, state.work_dir)
        cprintln(CYAN, "📁 Mounting Codex workspace history: $codex_history_dir")
    end

    # Add resolv.conf for DNS resolution if it exists
    if isfile("/etc/resolv.conf")
        resolv_conf_copy = joinpath(state.tools_prefix, "resolv.conf")
        try
            cp("/etc/resolv.conf", resolv_conf_copy; force=true, follow_symlinks=true)
            mounts["/etc/resolv.conf"] = Sandbox.MountInfo(resolv_conf_copy, Sandbox.MountType.ReadOnly)
        catch
            # If we can't copy resolv.conf, continue without it
        end
    end

    # CA certificates are now provided by BB2 toolchain at /opt/bb2-tools/etc/certs/
    # No need to mount additional certificates since BB2 provides them

    # Create environment following BB2 pattern
    env = Dict{String,String}(
        "HOME" => "/root",
        "PATH" => SANDBOX_PATH,
        "NODE_PATH" => "/opt/npm/lib/node_modules",
        "npm_config_prefix" => "/opt/npm",
        "npm_config_cache" => "/opt/npm/cache",
        "npm_config_userconfig" => "/opt/npm/.npmrc",
        "ANTHROPIC_API_KEY" => get(ENV, "ANTHROPIC_API_KEY", ""),
        "GOOGLE_API_KEY" => get(ENV, "GOOGLE_API_KEY", ""),
        "GEMINI_API_KEY" => get(ENV, "GEMINI_API_KEY", ""),
        "OPENAI_API_KEY" => get(ENV, "OPENAI_API_KEY", ""),
        "GROQ_API_KEY" => get(ENV, "GROQ_API_KEY", ""),
        # GITHUB_TOKEN/GH_TOKEN are deliberately not set: `git` and `gh` read
        # SANDBOX_GITHUB_TOKEN_FILE on demand, so the token stays out of the
        # environment of every other process in the session.
        "TERM" => get(ENV, "TERM", "xterm-256color"),
        "TERMINFO" => "/lib/terminfo",
        "LANG" => "C.UTF-8",
        "USER" => "root",
        "WORKSPACE" => workspace_mount,
        # Trailing separator keeps the default depot entries (e.g. a Julia
        # checkout's usr/share/julia bundled depot) appended after the user
        # depot; a bare path REPLACES the chain and hides bundled pkgimages.
        "JULIA_DEPOT_PATH" => "/root/.julia:",
        "IS_SANDBOX" => "1"
    )

    # Tell programs inside that the terminal is tmux. The host's socket isn't
    # mounted, so leave that field empty: tmux then uses its default server.
    isempty(get(ENV, "TMUX", "")) || (env["TMUX"] = ",0,0")

    # Add the environment and mounts of the BB2 toolchain
    env, source_trees = toolchain_source_trees(env)
    for (idx, (prefix, sources)) in enumerate(source_trees)
        tree_dir = toolchain_tree_dir(state.toolchain_dir, idx, prefix)
        mounts[prefix] = Sandbox.MountInfo(tree_dir, Sandbox.MountType.Overlayed)

        # BB2 sets no `LD_LIBRARY_PATH`, but generates an `ld.so.cache` to be layered onto
        # the `/etc` of the rootfs. Leave it out, and C++ programs still compile, and yet
        # none will start: the rootfs's own libstdc++ is older than the one they ask for.
        loader_config = BinaryBuilderToolchains.LOADER_CONFIG_DIR
        if any(source -> source_target(source) == loader_config, sources)
            layers = [joinpath(tree_dir, loader_config), joinpath(mounts["/"].host_path, "etc")]
            mounts["/etc"] = Sandbox.MountInfo(layers, Sandbox.MountType.Overlayed)
        end
    end

    # https://github.com/JuliaLang/NetworkOptions.jl/issues/41
    env["JULIA_SSL_CA_ROOTS_PATH"] = env["SSL_CERT_FILE"]

    # Create SandboxConfig following BB2 pattern
    Sandbox.SandboxConfig(
        mounts,
        env;
        hostname = "claudebox",
        persist = true,
        pwd = workspace_mount,
        stdin = stdin,
        stdout = stdout,
        stderr = stderr,
        verbose = false,
        multiarch = [host_platform, Platform("i686", "linux")]
    )
end

function run_sandbox(state::AppState)
    config = create_sandbox_config(state)

    # Determine workspace mount point
    workspace_mount = state.preserve_path ? state.work_dir : "/workspace"

    # Print session info
    cprintln(CYAN, "════════════════════════════════════════")
    cprintln(CYAN, "      Starting Sandbox Session")
    cprintln(CYAN, "════════════════════════════════════════")
    println()

    println("📁 Workspace: $(BOLD)$workspace_mount$(RESET) → $(state.work_dir)")
    if state.kvm
        println("🖥️  KVM: $(BOLD)/dev/kvm$(RESET) passed through (hardware virtualization enabled)")
    end
    if !isnothing(state.claude_profile)
        println("👤 Claude profile: $(BOLD)$(state.claude_profile)$(RESET)")
    end
    println("🚪 Exit with: $(BOLD)exit$(RESET) or $(BOLD)Ctrl+D$(RESET)")

    # Always use bash, but prepare to launch claude/gemini/opencode/codex if appropriate
    cli_installed = if state.use_codex
        state.codex_installed
    elseif state.use_opencode
        state.opencode_installed
    elseif state.use_gemini
        state.gemini_installed
    else
        state.claude_installed
    end
    if cli_installed
        cli_name = if state.use_codex
            "codex"
        elseif state.use_opencode
            "opencode"
        elseif state.use_gemini
            "gemini"
        else
            "claude"
        end
        println("\n🤖 Starting $(BOLD)$cli_name$(RESET) interactive session...")
        println("   Type your prompts and $cli_name will respond")
        if state.keep_bash
            println("   Use $(BOLD)exit$(RESET) to return to bash shell")
        else
            println("   Use $(BOLD)exit$(RESET) to leave the sandbox")
        end
    else
        println("\n🐚 Starting $(BOLD)bash$(RESET) shell...")
        if state.use_codex
            println("\n💡 To install codex:")
            println("   $(BOLD)npm install -g @openai/codex$(RESET)")
        elseif state.use_opencode
            println("\n💡 To install opencode:")
            println("   $(BOLD)curl -fsSL https://opencode.ai/install | bash$(RESET)")
        elseif state.use_gemini
            println("\n💡 To install gemini:")
            println("   $(BOLD)npm install -g @google/gemini-cli$(RESET)")
        else
            println("\n💡 To install claude-code:")
            println("   $(BOLD)curl -fsSL https://claude.ai/install.sh | bash$(RESET)")
        end
    end

    cmd = `/bin/bash --login`

    println()

    interactive_config = Sandbox.SandboxConfig(config; stdin=Base.stdin)

    # Run the sandbox
    Sandbox.with_executor() do exe
        # Create CLAUDE.md in the sandbox root
        claude_sandbox_section = ""
        if !isnothing(state.claude_sandbox_dir) && isdir(state.claude_sandbox_dir)
            claude_sandbox_section = """

## User Configuration

Your personal .claude_sandbox repository is mounted at `/root/.claude_sandbox`.

If you have a `CLAUDE_SANDBOX.md` file in that directory, it contains user-specific instructions and preferences.
Please check `/root/.claude_sandbox/CLAUDE_SANDBOX.md` for any custom configurations or instructions.
"""
        end

        kvm_section = ""
        if state.kvm
            kvm_section = """

## KVM Passthrough

`/dev/kvm` is passed through from the host, so hardware virtualization is
available inside the sandbox (firecracker microVMs, QEMU with `-accel kvm`,
rr recording inside guests via the virtual PMU).
"""
        end

        github_token_section = ""
        if has_sandbox_github_token(state)
            github_token_section = """

## GitHub Token Refresh

The host keeps the GitHub access token refreshed and writes the current token to
`$SANDBOX_GITHUB_TOKEN_FILE`. `git` and `gh` read that file automatically.
"""
        end

        claude_md_content = """
# ClaudeBox Sandbox Environment

You are running inside a ClaudeBox sandbox - a secure, isolated environment.

## Environment Details

- **Workspace**: Your files are mounted at `$workspace_mount`
- **Isolation**: This is a sandboxed environment with limited system access
- **Tools Available**:
  - Node.js and npm for JavaScript development
  - Git for version control
  - GitHub CLI (gh) for GitHub operations
  - GNU Make (make) and CMake 4.x (cmake) for build automation
  - LLD (ld.lld) for faster linking; use `-fuse-ld=lld`, or `-DLLVM_USE_LINKER=lld` when building LLVM
  - rr (record/replay) and gdb for debugging
  - ripgrep (rg) for fast text searching
  - Python 3 for Python development
  - Julia (nightly) via juliaup for Julia development
  - less for file viewing and pagination
  - procps utilities (ps, pgrep, top, etc.) for process management
  - BinaryBuilder2 Toolchain (GCC, Binutils, Glibc, etc.) for compiling C/C++ code
  - Standard Unix tools

## Important Notes

- You have full read/write access to `$workspace_mount`
- System directories are read-only or overlayed
- Network access is available
- The environment (including `/tmp`) may reset at any time; only `$workspace_mount` persists

## GitHub Integration

$(if isempty(state.github_token)
    "- No GitHub authentication configured"
elseif state.dangerous_github_auth
    "- GitHub authenticated with **DANGEROUS** permissions (repository creation, etc.)\n- ⚠️  Use caution with these elevated permissions!"
else
    "- GitHub authenticated with standard permissions\n- You can use git and gh commands\n- Repository creation and most admin actions are disabled\n- For broader permissions (repo creation, etc.), ask the user to restart with `claudebox --dangerous-github-auth`"
end)$claude_sandbox_section$github_token_section$kvm_section

## Tips

- Use the workspace directory for all file operations
- Do NOT place git worktrees, build trees, or any state you cannot cheaply regenerate under `/tmp` — it may be wiped mid-session. Put worktrees under `$workspace_mount/.worktrees/<name>` (add that path to `.git/info/exclude`) and keep plan/progress files in the repo or your memory directory
- Use `/tmp` only for genuinely disposable intermediates, and push work-in-progress branches to a remote early and often
- Git commits will use the configured user name and email
- The sandbox provides a consistent, clean environment
"""

        run(exe, config, `/bin/sh -c "mkdir /etc/claude-code && cat > /etc/claude-code/CLAUDE.md << 'EOF'
$claude_md_content
EOF"`)

        # Create a nice prompt and ensure PATH is set for bash
        if cmd.exec[1] == "/bin/bash"
            # Base bashrc content
            bashrc_content = """
# Claude Sandbox environment
export PS1="\\[\\033[32m\\][sandbox]\\[\\033[0m\\] \\w \\\$ "
export PATH="$SANDBOX_PATH"

# Helpful aliases
alias ll='ls -la'
alias la='ls -A'
alias l='ls -CF'
"""

            # Add auto-launch for the selected CLI if installed
            cli_installed = if state.use_codex
                state.codex_installed
            elseif state.use_opencode
                state.opencode_installed
            elseif state.use_gemini
                state.gemini_installed
            else
                state.claude_installed
            end
            if cli_installed
                # Use the command builder to create the command
                cli_cmd = build_cli_command(state; use_full_path=false)

                # Convert to shell string for bash
                full_command = Base.shell_escape_posixly(cli_cmd)

                # Get cli name and base command for display
                cli_name = if state.use_codex
                    "codex"
                elseif state.use_opencode
                    "opencode"
                elseif state.use_gemini
                    "gemini"
                else
                    "claude"
                end
                base_command = if state.use_codex
                    "$cli_name --dangerously-bypass-approvals-and-sandbox"
                elseif state.use_opencode
                    cli_name
                elseif state.use_gemini
                    cli_name
                else
                    "$cli_name --dangerously-skip-permissions"
                end

                if state.keep_bash
                    cmd = `$cmd -c "$full_command; echo \"🐚 Returned to bash shell. Run '$base_command' to start $cli_name again.\"; exec /bin/bash --login"`
                else
                    cmd = `$cmd -c $full_command`
                end
            end

            run(exe, config, `/bin/sh -c "cat > /root/.bashrc << 'EOF'
$bashrc_content
EOF"`)
        end
        # Upgrade libstd++/libatomic
        # NOTE: Be careful - if this goes into bashrc, claude may rerun it while node.js is running. cp overrides the file in-place, so if this is done while
        # node is running, it'll fail with SIGBUS.
        run(exe, config, `/bin/sh -c "cp /opt/bb2-x86_64-linux-gnu/gcc/x86_64-linux-gnu/lib64/libstdc++.so.6 /lib/x86_64-linux-gnu/; cp /opt/bb2-x86_64-linux-gnu/gcc/x86_64-linux-gnu/lib64/libatomic.so.1 /lib/x86_64-linux-gnu/"`)
        # Install i686 runtime libraries
        run(exe, config, `/bin/sh -c "mkdir -p /lib/i386-linux-gnu && cp /opt/i686-i686-linux-gnu/gcc/i686-linux-gnu/lib/libstdc++.so.6 /lib/i386-linux-gnu/ && cp /opt/i686-i686-linux-gnu/gcc/i686-linux-gnu/lib/libatomic.so.1 /lib/i386-linux-gnu/"`)

        run(exe, interactive_config, cmd)
    end
end

end # module ClaudeBox
