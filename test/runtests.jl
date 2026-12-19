using Test
using ClaudeBox
using ClaudeBox.Sandbox

# Check if running in CI (JULIA_PKGTEST is set by GitHub Actions)
const IS_CI = haskey(ENV, "JULIA_PKGTEST") || haskey(ENV, "CI")

@testset "ClaudeBox Tests" begin
    @testset "Argument Parsing" begin
        # Test help parsing
        options = ClaudeBox.parse_args(String["--help"])
        @test options["help"] == true

        # Test version parsing
        options = ClaudeBox.parse_args(String["--version"])
        @test options["version"] == true

        # Test reset parsing
        options = ClaudeBox.parse_args(String["--reset"])
        @test options["reset"] == true

        # Test work directory parsing
        options = ClaudeBox.parse_args(String["-w", "/tmp"])
        @test options["work_dir"] == "/tmp"

        # Test default work directory
        options = ClaudeBox.parse_args(String[])
        @test options["work_dir"] == pwd()

        # Test gemini parsing
        options = ClaudeBox.parse_args(String["--gemini"])
        @test options["gemini"] == true

        # Test gemini default is false
        options = ClaudeBox.parse_args(String[])
        @test options["gemini"] == false

        # Test opencode parsing
        options = ClaudeBox.parse_args(String["--opencode"])
        @test options["opencode"] == true

        # Test opencode default is false
        options = ClaudeBox.parse_args(String[])
        @test options["opencode"] == false

        # Test codex parsing
        options = ClaudeBox.parse_args(String["--codex"])
        @test options["codex"] == true

        # Test codex default is false
        options = ClaudeBox.parse_args(String[])
        @test options["codex"] == false

        # Test kvm parsing
        options = ClaudeBox.parse_args(String["--kvm"])
        @test options["kvm"] == true

        # Test kvm default is false
        options = ClaudeBox.parse_args(String[])
        @test options["kvm"] == false

        # Test worktree-rw parsing
        options = ClaudeBox.parse_args(String["--worktree-rw"])
        @test options["worktree_rw"] == true

        # Test worktree-rw default is false
        options = ClaudeBox.parse_args(String[])
        @test options["worktree_rw"] == false

        # Test profile parsing
        options = ClaudeBox.parse_args(String["--profile", "work"])
        @test options["profile"] == "work"

        options = ClaudeBox.parse_args(String["--profile=personal"])
        @test options["profile"] == "personal"

        # Test profile default is unset
        options = ClaudeBox.parse_args(String[])
        @test isnothing(options["profile"])
    end

    @testset "State Initialization" begin
        # Test state creation
        state = ClaudeBox.initialize_state(pwd())
        @test state isa ClaudeBox.AppState
        @test isdir(state.tools_prefix)
        @test isdir(state.claude_prefix)
        @test state.work_dir == pwd()
        @test state.claude_args == String[]
        @test state.use_gemini == false
        @test state.use_opencode == false
        @test state.use_codex == false
        @test isnothing(state.claude_profile)
        @test state.claude_home_dir == joinpath(state.claude_prefix, "claude_home")
        @test state.claude_json_path == joinpath(state.claude_prefix, "claude.json")

        # The tool directories are only known once the tools are deployed
        @test_throws "deploy_tools!" ClaudeBox.create_sandbox_config(state)

        # Test state creation with gemini flag
        state_gemini = ClaudeBox.initialize_state(pwd(), String[], false, false, true, false, false)
        @test state_gemini.use_gemini == true
        @test state_gemini.use_opencode == false
        @test state_gemini.use_codex == false

        # Test state creation with opencode flag
        state_opencode = ClaudeBox.initialize_state(pwd(), String[], false, false, false, true, false)
        @test state_opencode.use_gemini == false
        @test state_opencode.use_opencode == true
        @test state_opencode.use_codex == false

        # Test state creation with codex flag
        state_codex = ClaudeBox.initialize_state(pwd(), String[], false, false, false, false, true)
        @test state_codex.use_gemini == false
        @test state_codex.use_opencode == false
        @test state_codex.use_codex == true

        # Test gemini_home_dir is created
        @test isdir(state.gemini_home_dir)
        @test state.gemini_home_dir == joinpath(state.claude_prefix, "gemini_home")

        # Test opencode_home_dir is created
        @test isdir(state.opencode_home_dir)
        @test state.opencode_home_dir == joinpath(state.claude_prefix, "opencode_home")
        # Test opencode bin directory is created (for native installation)
        @test isdir(joinpath(state.opencode_home_dir, "bin"))

        # Test codex_home_dir is created
        @test isdir(state.codex_home_dir)
        @test state.codex_home_dir == joinpath(state.claude_prefix, "codex_home")

        # Test Claude Code profile separates login/settings paths but not history.
        state_profile = ClaudeBox.initialize_state(pwd(), String[], false, false, false, false, false, false, "work")
        @test state_profile.claude_profile == "work"
        @test state_profile.claude_home_dir == joinpath(state_profile.claude_prefix, "profiles", "work", "claude_home")
        @test state_profile.claude_json_path == joinpath(state_profile.claude_prefix, "profiles", "work", "claude.json")
        @test state_profile.local_dir == state.local_dir
        @test ClaudeBox.claude_project_history_dir(state_profile.work_dir) == ClaudeBox.claude_project_history_dir(state.work_dir)
        @test ClaudeBox.claude_project_mount_path("/workspace") == "/root/.claude/projects/-workspace"

        # Test KVM passthrough is off by default and can be enabled
        @test state.kvm == false
        state_kvm = ClaudeBox.initialize_state(pwd(), String[], false, false, false, false, false, false, nothing, true)
        @test state_kvm.kvm == true

        # Test git worktree gitdir mounts are read-only by default and can be made read-write
        @test state.worktree_rw == false
        state_wt_rw = ClaudeBox.initialize_state(pwd(), String[], false, false, false, false, false, false, nothing, false, true)
        @test state_wt_rw.worktree_rw == true

        # Test Codex history is separated by workspace under the selected Codex root.
        @test ClaudeBox.codex_workspace_history_name("/tmp/my-project") == "-tmp-my-project"
        mktempdir() do codex_root
            mounts = Dict{String,Sandbox.MountInfo}()
            history_dir = ClaudeBox.add_codex_workspace_history_mounts!(mounts, codex_root, "/tmp/my-project")
            @test history_dir == joinpath(codex_root, "workspace_history", "-tmp-my-project")
            @test isfile(joinpath(history_dir, "history.jsonl"))
            @test isdir(joinpath(history_dir, "sessions"))
            @test isdir(joinpath(history_dir, "shell_snapshots"))
            @test mounts["/root/.codex/history.jsonl"].host_path == joinpath(history_dir, "history.jsonl")
            @test mounts["/root/.codex/sessions"].host_path == joinpath(history_dir, "sessions")
            @test mounts["/root/.codex/shell_snapshots"].host_path == joinpath(history_dir, "shell_snapshots")
        end
    end

    @testset "Git Worktree Mounts" begin
        # A workspace whose `.git` is a real directory is not a worktree.
        mktempdir() do dir
            mkdir(joinpath(dir, ".git"))
            @test isempty(ClaudeBox.git_worktree_gitdirs(dir))
        end

        # A workspace with no `.git` at all is not a worktree.
        mktempdir() do dir
            @test isempty(ClaudeBox.git_worktree_gitdirs(dir))
        end

        mktempdir() do root
            root = realpath(root)
            git(dir, args) = run(`git -C $dir -c user.name=Test -c user.email=test@example.com -c protocol.file.allow=always $args`)
            function repo(name)
                path = mkpath(joinpath(root, name))
                git(path, `init --quiet`)
                git(path, `commit --quiet --allow-empty -m first`)
                return path
            end
            workspace(name, gitdir) = (path = mkpath(joinpath(root, name)); write(joinpath(path, ".git"), "gitdir: $gitdir\n"); path)
            gitdirs = ClaudeBox.git_worktree_gitdirs

            # For a worktree, return the main repository's `.git`, which contains
            # the worktree's gitdir
            main = repo("main")
            common = joinpath(main, ".git")
            wt = joinpath(root, "wt")
            git(main, `worktree add --quiet $wt`)
            meta = joinpath(common, "worktrees", "wt")
            @test gitdirs(wt) == [common]
            # Also with relative links, and through a symlink to the workspace
            write(joinpath(wt, ".git"), "gitdir: ../main/.git/worktrees/wt\n")
            write(joinpath(meta, "gitdir"), "../../../../wt/.git\n")
            @test gitdirs(wt) == [common]
            symlink(wt, joinpath(root, "wt-link"))
            @test gitdirs(joinpath(root, "wt-link")) == [common]

            # For a submodule, return its gitdir
            super = repo("super")
            git(super, `submodule --quiet add $main sub`)
            @test gitdirs(joinpath(super, "sub")) == [joinpath(super, ".git", "modules", "sub")]
            # This moves `core.worktree` to another file
            git(joinpath(super, "sub"), `sparse-checkout set dir`)
            @test isfile(joinpath(super, ".git", "modules", "sub", "config.worktree"))
            @test gitdirs(joinpath(super, "sub")) == [joinpath(super, ".git", "modules", "sub")]

            # A separate git directory has no link back to the workspace
            git(root, `clone --quiet --separate-git-dir=$root/separate $main separate-wt`)
            @test isempty(gitdirs(joinpath(root, "separate-wt")))

            # A sandbox can write to the workspace, so `.git` may name anything
            secret = mkpath(joinpath(root, "secret"))
            @test isempty(gitdirs(workspace("evil1", secret)))
            @test isempty(gitdirs(workspace("evil2", "/")))
            @test isempty(gitdirs(workspace("evil3", common)))
            @test isempty(gitdirs(workspace("evil4", meta)))  # another workspace's
            @test isempty(gitdirs(workspace("evil5", joinpath(super, ".git", "modules", "sub"))))

            # A fake gitdir inside the workspace must not expose what is outside
            evil = workspace("worktrees", joinpath(root, "worktrees", "fake"))
            mkpath(joinpath(evil, "fake"))
            write(joinpath(evil, "fake", "gitdir"), joinpath(evil, ".git"))
            @test isempty(gitdirs(evil))

            # With --worktree-rw a sandbox can also write to the main `.git`
            write(joinpath(meta, "commondir"), secret)
            @test gitdirs(wt) == [common]
            forged = mkpath(joinpath(common, "forged"))
            write(joinpath(forged, "gitdir"), joinpath(wt, ".git"))
            write(joinpath(forged, "commondir"), secret)
            write(joinpath(wt, ".git"), "gitdir: $forged\n")
            @test isempty(gitdirs(wt))
            symlink(secret, joinpath(common, "link"))
            write(joinpath(wt, ".git"), "gitdir: $common/link\n")
            @test isempty(gitdirs(wt))
            symlink(joinpath(common, "worktrees"), joinpath(secret, "worktrees"))
            write(joinpath(wt, ".git"), "gitdir: $secret/worktrees/wt\n")
            @test isempty(gitdirs(wt))
        end
    end

    @testset "Tool versions" begin
        # These use fake tools, as CI skips the tests that deploy the real ones
        artifact(dir, files...) = (foreach(f -> (mkpath(dirname(joinpath(dir, f))); write(joinpath(dir, f), f)), files); dir)
        locked(root, name) = name in ClaudeBox.tool_versions_in_use(root)
        days_ago(n) = time() - n * 24 * 60 * 60
        function set_age(path, days)
            f = Base.Filesystem.open(path, ClaudeBox.JL_O_RDONLY)
            try
                Base.Filesystem.futime(f, days_ago(days), days_ago(days))
            finally
                close(f)
            end
        end
        leftovers(root) = filter(startswith("."), readdir(root))

        @testset "Keys" begin
            @test ClaudeBox.tool_version_key(["a"]) == ClaudeBox.tool_version_key(["a"])
            @test occursin(r"^[0-9a-f]{16}$", ClaudeBox.tool_version_key(["a"]))
            @test ClaudeBox.tool_version_key(["ab", "c"]) != ClaudeBox.tool_version_key(["a", "bc"])

            key = ClaudeBox.jll_tools_key(["/a", "/b"], ["bin/gh" => "1"])
            @test key == ClaudeBox.jll_tools_key(["/b", "/a"], ["bin/gh" => "1"])
            @test key != ClaudeBox.jll_tools_key(["/a", "/c"], ["bin/gh" => "1"])
            @test key != ClaudeBox.jll_tools_key(["/a", "/b"], ["bin/gh" => "2"])
            @test key != ClaudeBox.jll_tools_key(["/a", "/b"], [])

            S = ClaudeBox.BinaryBuilderSources
            platform = Base.BinaryPlatforms.Platform("x86_64", "linux")
            jll(target; version=v"1.0.0") = S.JLLSource("Foo_jll", platform; target, version)
            generated(target) = S.GeneratedSource(identity, "name"; target)
            toolchain(sources...; prefix="/opt/a") = ClaudeBox.toolchain_key([prefix => S.AbstractSource[sources...]])
            key = toolchain(jll("x"), generated("y"))
            @test key == toolchain(jll("x"), generated("y"))
            @test key != toolchain(jll("z"), generated("y"))
            @test key != toolchain(jll("x"), generated("z"))
            @test key != toolchain(jll("x"; version=v"1.0.1"), generated("y"))
            @test key != toolchain(jll("x"), generated("y"); prefix="/opt/b")
        end

        @testset "Deploying JLL tools" begin
            mktempdir() do dir
                gh = artifact(joinpath(dir, "artifact"), "bin/gh", "bin/tool")
                dest = mkpath(joinpath(dir, "dest"))
                scripts = ClaudeBox.github_auth_helpers()
                @test ClaudeBox.deploy_jll_tools(dest, [gh], scripts) == [gh]
                @test read(joinpath(dest, "bin", "tool"), String) == "bin/tool"
                for (name, content) in scripts
                    @test read(joinpath(dest, name), String) == content
                    @test (filemode(joinpath(dest, name)) & 0o777) == 0o755
                end
                # The scripts must replace hardlinks, not write to the artifact
                @test read(joinpath(gh, "bin", "gh"), String) == "bin/gh"
                @test (filemode(joinpath(gh, "bin", "gh")) & 0o111) == 0
            end
        end

        @testset "Cached resolution" begin
            mktempdir() do root
                manifest = Ref("")
                resolved = Ref(0)
                resolve() = ClaudeBox.cached_resolution(() -> ["project", manifest[]], root) do
                    resolved[] += 1
                    isempty(manifest[]) && (manifest[] = "created")
                    return ["/artifact/$(manifest[])", "/artifact/2"]
                end
                # The first call creates the manifest, and the result is saved for that
                @test resolve() == ["/artifact/created", "/artifact/2"]
                @test resolve() == ["/artifact/created", "/artifact/2"]
                @test resolved[] == 1
                manifest[] = "changed"
                @test resolve() == ["/artifact/changed", "/artifact/2"]
                @test resolved[] == 2
                manifest[] = ""
                resolve()
                @test resolved[] == 3

                cached = readdir(joinpath(root, "resolved"); join=true)
                @test length(cached) == 2
                set_age(first(cached), 15)
                ClaudeBox.collect_old_tool_versions(root)
                @test readdir(joinpath(root, "resolved"); join=true) == cached[2:2]
                @test isempty(ClaudeBox.tool_versions(root))
            end
        end

        @testset "Acquiring" begin
            mktempdir() do root
                deployed = Ref(0)
                deploy(content) = dir -> begin
                    deployed[] += 1
                    write(joinpath(dir, "tool"), content)
                    return ["/artifact/1", "/artifact/2"]
                end

                dir1, lock1 = ClaudeBox.acquire_tool_version(deploy("v1"), root, "tools", "1")
                @test dir1 == joinpath(root, "tools-1")
                @test read(joinpath(dir1, "tool"), String) == "v1"
                @test readlines(joinpath(dir1, ClaudeBox.ARTIFACT_LIST)) == ["/artifact/1", "/artifact/2"]
                @test (filemode(dir1) & 0o777) == 0o755
                @test locked(root, "tools-1")

                # The same version is shared, and stays locked until both are done
                dir1b, lock1b = ClaudeBox.acquire_tool_version(deploy("other"), root, "tools", "1")
                @test dir1b == dir1
                @test deployed[] == 1

                # A new version leaves the old one as it was
                inode = stat(dir1).inode
                dir2, lock2 = ClaudeBox.acquire_tool_version(deploy("v2"), root, "tools", "2")
                @test deployed[] == 2
                @test read(joinpath(dir2, "tool"), String) == "v2"
                @test read(joinpath(dir1, "tool"), String) == "v1"
                @test stat(dir1).inode == inode

                close(lock1)
                @test locked(root, "tools-1")
                close(lock1b)
                @test !locked(root, "tools-1")
                @test locked(root, "tools-2")
                close(lock2)

                # A failed deployment leaves nothing behind, and can be retried
                @test_throws ErrorException("failed") ClaudeBox.acquire_tool_version(root, "tools", "3") do dir
                    write(joinpath(dir, "tool"), "partial")
                    error("failed")
                end
                @test !ispath(joinpath(root, "tools-3"))
                @test isempty(leftovers(root))
                @test !any(name -> locked(root, name), ["tools-1", "tools-2"])
                @test ClaudeBox.with_unused_tool_version(Returns(nothing), root, "tools-3")
                dir3, lock3 = ClaudeBox.acquire_tool_version(deploy("v3"), root, "tools", "3")
                @test read(joinpath(dir3, "tool"), String) == "v3"
                close(lock3)

                # If another launch deploys the version in the meantime, use that one
                dir4, lock4 = ClaudeBox.acquire_tool_version(root, "tools", "4") do dir
                    _, lock = ClaudeBox.acquire_tool_version(deploy("winner"), root, "tools", "4")
                    close(lock)
                    return deploy("loser")(dir)
                end
                @test read(joinpath(dir4, "tool"), String) == "winner"
                @test isempty(leftovers(root))
                close(lock4)
            end
        end

        @testset "Lock descriptors" begin
            # NFS needs a writable descriptor for an exclusive lock, but sandboxes
            # inherit the one for the shared lock
            mktempdir() do root
                F_GETFL = Cint(3)
                access_mode(file) = (@ccall fcntl(fd(file)::RawFD, F_GETFL::Cint)::Cint) & 3
                shared = ClaudeBox.open_tool_lock(root, "tools-1")
                @test access_mode(shared) == ClaudeBox.JL_O_RDONLY
                close(shared)
                exclusive = ClaudeBox.open_tool_lock(root, "tools-1"; writable=true)
                @test access_mode(exclusive) == ClaudeBox.JL_O_RDWR
                close(exclusive)
            end
        end

        @testset "Cleanup" begin
            mktempdir() do dir
                root = mkpath(joinpath(dir, "versions"))
                shared = artifact(joinpath(dir, "shared"), "lib/shared")
                kept = artifact(joinpath(dir, "kept"), "lib/kept")
                function add(key, artifacts...; age=30)
                    _, lock = ClaudeBox.acquire_tool_version(root, "tools", key) do staging
                        ClaudeBox.deploy_jll_tools(staging, collect(artifacts), [])
                    end
                    set_age(ClaudeBox.tool_lock_path(root, "tools-$key"), age)
                    return lock
                end
                close(add("a", shared))
                close(add("b", shared, kept))
                close(add("installed", kept))
                close(add("recent", shared; age=13))
                in_use = add("in-use", shared)
                all_versions = sort(["tools-a", "tools-b", "tools-installed", "tools-recent", "tools-in-use"])

                # Nothing to gain while the artifacts are still installed
                ClaudeBox.collect_old_tool_versions(root)
                @test ClaudeBox.tool_versions(root) == all_versions

                # Two versions with files from the same deleted artifact are both removed
                rm(shared; recursive=true)
                ClaudeBox.collect_old_tool_versions(root)
                @test ClaudeBox.tool_versions(root) == ["tools-in-use", "tools-installed", "tools-recent"]
                @test isfile(joinpath(root, "tools-in-use", "lib", "shared"))
                @test isfile(joinpath(kept, "lib", "kept"))
                @test isempty(leftovers(root))
                # The lock files must stay
                @test length(readdir(joinpath(root, "locks"))) == 5

                close(in_use)
                ClaudeBox.collect_old_tool_versions(root)
                @test ClaudeBox.tool_versions(root) == ["tools-installed", "tools-recent"]

                # Using a version again makes it recent
                artifact(shared, "lib/shared")
                close(add("again", shared))
                rm(shared; recursive=true)
                close(ClaudeBox.acquire_tool_version(error, root, "tools", "again")[2])
                ClaudeBox.collect_old_tool_versions(root)
                @test "tools-again" in ClaudeBox.tool_versions(root)

                # Leftovers of interrupted launches
                for (name, age) in (".staging-old" => 2, ".trash-old" => 2, ".staging-new" => 0, ".trash-new" => 0)
                    mkpath(joinpath(root, name, "content"))
                    set_age(joinpath(root, name), age)
                end
                ClaudeBox.collect_old_tool_versions(root)
                @test leftovers(root) == [".staging-new", ".trash-new"]

                # `--reset` removes everything that is not in use
                _, lock = ClaudeBox.acquire_tool_version(error, root, "tools", "installed")
                ClaudeBox.remove_unused_tool_versions(Returns(true), root)
                @test ClaudeBox.tool_versions(root) == ["tools-installed"]
                close(lock)
            end
        end

        @testset "Reset" begin
            mktempdir() do dir
                ClaudeBox.Scratch.with_scratch_directory(dir) do
                    state = ClaudeBox.initialize_state(pwd())
                    root = state.tool_versions_prefix
                    @test startswith(root, dir)
                    _, lock = ClaudeBox.acquire_tool_version(dir -> ["/"], root, "tools", "used")
                    close(ClaudeBox.acquire_tool_version(dir -> ["/"], root, "tools", "unused")[2])
                    ClaudeBox.cached_resolution(() -> ["/"], () -> ["inputs"], root)

                    ClaudeBox.reset_tools()
                    @test ClaudeBox.tool_versions(root) == ["tools-used"]
                    @test !ispath(joinpath(root, "resolved"))
                    @test !ispath(state.tools_prefix)
                    @test isdir(state.claude_prefix)

                    ClaudeBox.reset_all()
                    @test isempty(ClaudeBox.tool_versions(root))
                    @test !ispath(state.claude_prefix)
                    close(lock)
                end
            end
        end

        @testset "Lock outlives claudebox" begin
            # If claudebox is killed, its sandbox keeps running, and must keep the lock
            mktempdir() do root
                script = """
                    include($(repr(joinpath(pkgdir(ClaudeBox), "src", "tool_versions.jl"))))
                    acquire_tool_version(dir -> String[], $(repr(root)), "tools", "1")
                    child = run(`sleep 600`; wait=false)
                    println(getpid(child))
                    wait(child)
                """
                claudebox = open(`$(Base.julia_cmd()) --project=$(Base.active_project()) -e $script`)
                child = parse(Int32, readline(claudebox))
                try
                    @test locked(root, "tools-1")
                    kill(claudebox, Base.SIGKILL)
                    wait(claudebox)
                    @test locked(root, "tools-1")
                finally
                    ccall(:kill, Cint, (Cint, Cint), child, Base.SIGKILL)
                end
                @test timedwait(() -> !locked(root, "tools-1"), 10) == :ok
            end
        end
    end

    @testset "Copy of the tools project" begin
        mktempdir() do root
            source = mkpath(joinpath(root, "installed", "tools"))
            project = joinpath(source, "Project.toml")
            write(project, "[deps]\n")
            chmod(project, 0o444)  # like a package installed by Pkg
            prefix = joinpath(root, "scratch")

            # Pkg can modify the copy, which is kept
            dir = ClaudeBox.tools_project_dir(prefix, source)
            @test readdir(dir) == ["Project.toml"]
            @test read(joinpath(dir, "Project.toml"), String) == "[deps]\n"
            @test (filemode(joinpath(dir, "Project.toml")) & 0o200) != 0
            write(joinpath(dir, "Project.toml"), "[sources]\n")
            write(joinpath(dir, "Manifest.toml"), "resolved")
            @test ClaudeBox.tools_project_dir(prefix, source) == dir
            @test read(joinpath(dir, "Manifest.toml"), String) == "resolved"
            @test read(project, String) == "[deps]\n"
            @test readdir(source) == ["Project.toml"]

            # There is another copy if the original changes or gets a manifest, or for
            # another installation
            manifest = joinpath(source, "Manifest.toml")
            write(manifest, "manifest")
            with_manifest = ClaudeBox.tools_project_dir(prefix, source)
            @test read(joinpath(with_manifest, "Manifest.toml"), String) == "manifest"
            other = cp(source, joinpath(root, "other"))
            dirs = [dir, with_manifest, ClaudeBox.tools_project_dir(prefix, other)]
            @test allunique(dirs)
            @test sort(readdir(joinpath(prefix, "tools_projects"); join=true)) == sort(dirs)
        end
    end

    @testset "GitHub Token Refresh" begin
        using JSON

        mktempdir() do dir
            state = ClaudeBox.initialize_state(pwd())
            state.tools_prefix = joinpath(dir, "tools")
            state.claude_prefix = joinpath(dir, "settings")
            state.github_token = "test-token"
            state.github_refresh_token = "test-refresh-token"
            state.github_token_expires_at = time() + 3600

            @test ClaudeBox.has_github_refresh_token(state)
            @test ClaudeBox.seconds_until_github_token_refresh(state) > 3000
            @test ClaudeBox.next_github_token_refresh_retry_delay(ClaudeBox.GITHUB_TOKEN_REFRESH_INITIAL_RETRY_SECONDS) == 10 * 60.0
            @test ClaudeBox.next_github_token_refresh_retry_delay(ClaudeBox.GITHUB_TOKEN_REFRESH_MAX_RETRY_SECONDS) == ClaudeBox.GITHUB_TOKEN_REFRESH_MAX_RETRY_SECONDS

            ClaudeBox.write_sandbox_github_token(state)
            token_file = ClaudeBox.github_token_file(state)
            @test isfile(token_file)
            @test read(token_file, String) == "test-token"
            @test (filemode(token_file) & 0o077) == 0

            token_dir = joinpath(dir, "tokens")
            ClaudeBox.save_github_tokens(token_dir, "access", "refresh", false; expires_at=1234.5)
            tokens = ClaudeBox.load_github_tokens(token_dir)
            @test tokens.access_token == "access"
            @test tokens.refresh_token == "refresh"
            @test tokens.expires_at == 1234.5

            # Saved tokens are private, including files left by older versions
            saved = joinpath(token_dir, "github_tokens.json")
            saved_dangerous = joinpath(token_dir, "github_tokens_dangerous.json")
            @test (filemode(saved) & 0o777) == 0o600
            write(saved_dangerous, "{}")
            chmod(saved, 0o664)
            chmod(saved_dangerous, 0o664)
            @test ClaudeBox.load_github_tokens(token_dir).refresh_token == "refresh"
            @test (filemode(saved) & 0o777) == 0o600
            @test (filemode(saved_dangerous) & 0o777) == 0o600
            @test sort(readdir(token_dir)) == ["github_tokens.json", "github_tokens_dangerous.json"]

            helpers = Dict(ClaudeBox.github_auth_helpers())
            credential_content = helpers["bin/git-credential-gh"]
            @test occursin(ClaudeBox.SANDBOX_GITHUB_TOKEN_FILE, credential_content)
            @test occursin("GITHUB_TOKEN", credential_content)

            wrapper_content = helpers["bin/gh"]
            @test occursin(ClaudeBox.SANDBOX_GITHUB_TOKEN_FILE, wrapper_content)
            @test occursin("exec /opt/gh_cli/bin/gh", wrapper_content)

            cmd = string(ClaudeBox.build_cli_command(state))
            @test !occursin("--mcp-config", cmd)

            oauth_error = Dict(
                "error" => "bad_refresh_token",
                "error_description" => "The refresh token is invalid"
            )
            @test ClaudeBox.GitHubAuth.oauth_error_message(oauth_error) == "bad_refresh_token: The refresh token is invalid"
            @test !ClaudeBox.GitHubAuth.token_refresh_error_is_retryable(oauth_error)
            @test ClaudeBox.GitHubAuth.token_refresh_error_is_retryable(Dict("error" => "temporarily_unavailable"))
            @test ClaudeBox.GitHubAuth.http_status_is_retryable(500)
            @test !ClaudeBox.GitHubAuth.http_status_is_retryable(400)

            state.github_refresh_token = nothing
            refresh_result = ClaudeBox.refresh_github_token_result!(state)
            @test refresh_result.success == false
            @test refresh_result.retryable == false
            @test occursin("no GitHub refresh token", refresh_result.reason)
        end
    end

    @testset "GitHub token isolation between sessions" begin
        mktempdir() do dir
            function session(; dangerous=false, no_auth=false)
                state = ClaudeBox.initialize_state(pwd(), String[], false, dangerous, false, false, false, false, nothing, false, false, no_auth)
                if no_auth
                    # Nothing is loaded, whatever is saved on this machine
                    @test isempty(state.github_token)
                    @test isnothing(state.github_refresh_token)
                end
                state.claude_prefix = dir
                no_auth || ClaudeBox.reload_github_tokens!(state)
                return state
            end
            sandbox_token(state) = read(ClaudeBox.github_token_file(state), String)
            response(access, refresh) = ClaudeBox.GitHubAuth.AccessTokenResponse(access, "bearer", "", refresh, 8 * 3600, nothing)
            never_refresh(_; dangerous_mode) = error("unexpected refresh")

            ClaudeBox.save_github_tokens(dir, "std-1", "std-refresh-1", false; expires_at=time() + 3600)
            ClaudeBox.save_github_tokens(dir, "danger-1", "danger-refresh-1", true; expires_at=time() + 3600)

            # Each mode has its own directory, and neither contains the other
            standard, dangerous = session(), session(dangerous=true)
            ClaudeBox.publish_saved_github_token!(standard)
            ClaudeBox.publish_saved_github_token!(dangerous)
            @test sandbox_token(standard) == "std-1"
            @test sandbox_token(dangerous) == "danger-1"
            @test dirname(ClaudeBox.github_auth_dir(standard)) == dirname(ClaudeBox.github_auth_dir(dangerous))
            @test ClaudeBox.github_auth_dir(standard) != ClaudeBox.github_auth_dir(dangerous)
            @test ClaudeBox.has_sandbox_github_token(standard)

            # Neither can plant git hooks in the other's clone of .claude_sandbox
            @test ClaudeBox.claude_sandbox_repo_dir(standard) == joinpath(dir, "claude_sandbox_repo")
            @test ClaudeBox.claude_sandbox_repo_dir(dangerous) == joinpath(dir, "claude_sandbox_repo_dangerous")

            # A leftover token file is not given to --no-github-auth or to an
            # unauthenticated session
            @test !ClaudeBox.has_sandbox_github_token(session(no_auth=true))
            unauthenticated = session()
            unauthenticated.github_token = ""
            @test !ClaudeBox.has_sandbox_github_token(unauthenticated)
            ClaudeBox.write_sandbox_github_token(unauthenticated)
            @test sandbox_token(standard) == "std-1"

            # One session refreshes; the other picks up the result instead of
            # using its own, now invalid, refresh token
            other = session()
            auth_dir_inode = stat(ClaudeBox.github_auth_dir(standard)).inode
            used = String[]
            result = ClaudeBox.refresh_github_token_result!(standard; refresh=(token; dangerous_mode) -> begin
                push!(used, token)
                @test !dangerous_mode
                (response = response("std-2", "std-refresh-2"), reason = "", retryable = true)
            end)
            @test result.success
            @test used == ["std-refresh-1"]
            @test other.github_token == "std-1"
            @test ClaudeBox.refresh_github_token_result!(other; refresh=never_refresh).success
            @test other.github_token == "std-2"
            @test other.github_refresh_token == "std-refresh-2"
            @test ClaudeBox.has_fresh_github_token(other)
            @test sandbox_token(other) == "std-2"
            @test sandbox_token(dangerous) == "danger-1"
            # Running sandboxes have the directory mounted, so it must be kept
            @test stat(ClaudeBox.github_auth_dir(standard)).inode == auth_dir_inode

            # A session holding an old token does not publish it over a newer one
            other.github_token = "std-1"
            ClaudeBox.publish_saved_github_token!(other)
            @test sandbox_token(other) == "std-2"

            # A failed refresh is reported, and releases the lock
            failure(_; dangerous_mode) = (response = nothing, reason = "nope", retryable = false)
            result = ClaudeBox.refresh_github_token_result!(standard; refresh=failure)
            @test !result.success
            @test result.reason == "nope"
            @test !any(endswith(".lock"), readdir(dir))
        end

        @test ClaudeBox._main(["--no-github-auth", "--dangerous-github-auth"]) == 1
    end

    @testset ".claude_sandbox sync command" begin
        mktempdir() do dir
            origin = joinpath(dir, "origin")
            clone = mkpath(joinpath(dir, "clone"))
            run(`git init --quiet $origin`)
            commit(msg) = run(`git -C $origin -c user.name=Test -c user.email=test@example.com commit --quiet --allow-empty -m $msg`)
            subject() = readchomp(`git -C $clone log -1 --format=%s`)
            sync = ClaudeBox.claude_sandbox_sync_cmd(origin, clone)

            commit("first")
            run(sync)
            @test subject() == "first"

            # Updating cleans up clones in which older versions recorded a token
            run(`git -C $clone remote set-url origin https://old-token@github.com/test/.claude_sandbox.git`)
            run(`git -C $clone config credential.helper store`)
            commit("second")
            run(sync)
            @test subject() == "second"
            @test readchomp(`git -C $clone remote get-url origin`) == origin
            config = read(joinpath(clone, ".git", "config"), String)
            @test !occursin("token", config)
            @test !occursin("credential", config)

            # Failures are reported
            rm(origin; recursive=true)
            @test !success(sync)
        end
    end

    # Skip tests requiring full environment setup in CI (requires JuliaHub authentication)
    if !IS_CI
    @testset "Git Config in Sandbox" begin
        # Create a test state and set up environment
        state = ClaudeBox.initialize_state(pwd())
        ClaudeBox.setup_environment!(state)

        # Create sandbox config
        config = ClaudeBox.create_sandbox_config(state)

        # Verify that gitconfig file is created
        gitconfig_path = joinpath(state.tools_prefix, "gitconfig")
        @test isfile(gitconfig_path)

        # Read and verify gitconfig contents
        gitconfig_content = read(gitconfig_path, String)

        # Verify expected sections and keys
        @test contains(gitconfig_content, "[http]")
        @test contains(gitconfig_content, "sslCAInfo = /opt/bb2-tools/etc/certs/ca-certificates.crt")

        @test contains(gitconfig_content, "[user]")
        @test contains(gitconfig_content, "name =")
        @test contains(gitconfig_content, "email =")

        @test contains(gitconfig_content, "[credential]")
        @test contains(gitconfig_content, "helper = /opt/build_tools/bin/git-credential-gh")

        @test contains(gitconfig_content, "[url \"https://github.com/\"]")
        @test contains(gitconfig_content, "insteadOf = git@github.com:")
        @test contains(gitconfig_content, "insteadOf = ssh://git@github.com/")

        # Verify credential helper script exists
        credential_helper_path = joinpath(state.build_tools_dir, "bin", "git-credential-gh")
        @test isfile(credential_helper_path)

        # Verify mount configuration includes gitconfig
        mounts = config.mounts
        @test haskey(mounts, "/root/.gitconfig")
        @test mounts["/root/.gitconfig"].host_path == gitconfig_path

        # The GitHub token must only be exposed via the token file, not the environment
        state.github_token = "test-token"
        env = ClaudeBox.create_sandbox_config(state).env
        @test !haskey(env, "GITHUB_TOKEN")
        @test !haskey(env, "GH_TOKEN")
        @test !any(contains("test-token"), values(env))

        # Inside tmux, TMUX is set, but without naming the host's socket
        withenv("TMUX" => "/tmp/tmux-1000/default,1,0") do
            @test ClaudeBox.create_sandbox_config(state).env["TMUX"] == ",0,0"
        end
        for outside in (nothing, "")
            withenv("TMUX" => outside) do
                @test !haskey(ClaudeBox.create_sandbox_config(state).env, "TMUX")
            end
        end

        # The mount follows the auth mode, at the same path inside the sandbox
        mktempdir() do dir
            token_mount(state) = get(ClaudeBox.create_sandbox_config(state).mounts, ClaudeBox.SANDBOX_GITHUB_AUTH_DIR, nothing)
            state.claude_prefix = dir
            for dangerous in (false, true)
                state.dangerous_github_auth = dangerous
                ClaudeBox.write_sandbox_github_token(state)
                @test token_mount(state).host_path == realpath(ClaudeBox.github_auth_dir(state))
            end
            state.no_github_auth = true
            @test token_mount(state) === nothing

            # Without a token, .claude_sandbox is the last synced copy, read-only
            repo_mount(state) = get(ClaudeBox.create_sandbox_config(state).mounts, "/root/.claude_sandbox", nothing)
            state.github_token = ""
            ClaudeBox.handle_claude_sandbox_repo!(state)
            @test repo_mount(state) === nothing
            repo = ClaudeBox.claude_sandbox_repo_dir(state)
            mkpath(joinpath(repo, ".git"))
            ClaudeBox.handle_claude_sandbox_repo!(state)
            @test repo_mount(state).host_path == realpath(repo)
            @test repo_mount(state).type == ClaudeBox.Sandbox.MountType.ReadOnly
            state.github_token = "test-token"
            @test repo_mount(state).type == ClaudeBox.Sandbox.MountType.ReadWrite
        end
    end

    @testset "Host git config identity" begin
        mktempdir() do dir
            cfg = joinpath(dir, "gitconfig")
            # Point git at a controlled global config and ignore system config, so
            # the test exercises git's normal resolution without hard-coded paths.
            # Run from the (non-repo) temp dir so no local config leaks in.
            withenv("GIT_CONFIG_GLOBAL" => cfg, "GIT_CONFIG_NOSYSTEM" => "1") do
                cd(dir) do
                    # Missing/empty config yields nothing
                    @test ClaudeBox.host_git_config("user.name") === nothing

                    # Populated identity is read back
                    write(cfg, """
                    [user]
                        name = Ada Lovelace
                        email = ada@example.com
                    """)
                    @test ClaudeBox.host_git_config("user.name") == "Ada Lovelace"
                    @test ClaudeBox.host_git_config("user.email") == "ada@example.com"

                    # Unset key yields nothing
                    @test ClaudeBox.host_git_config("user.signingkey") === nothing
                end
            end
        end
    end

    @testset "Git Worktree Mount Type" begin
        # A workspace that is a git worktree gets its external common dir
        # mounted read-only by default, and read-write with --worktree-rw.
        mktempdir() do root
            root = realpath(root)
            main = joinpath(root, "main")
            common = joinpath(main, ".git")
            wt = joinpath(root, "wt")
            run(`git init --quiet $main`)
            run(`git -C $main -c user.name=Test -c user.email=test@example.com commit --quiet --allow-empty -m first`)
            run(`git -C $main worktree add --quiet $wt`)

            state_ro = ClaudeBox.initialize_state(wt)
            ClaudeBox.deploy_tools!(state_ro)
            config_ro = ClaudeBox.create_sandbox_config(state_ro)
            @test haskey(config_ro.mounts, common)
            @test config_ro.mounts[common].host_path == common
            @test config_ro.mounts[common].type == Sandbox.MountType.ReadOnly

            state_rw = ClaudeBox.initialize_state(wt, String[], false, false, false, false, false, false, nothing, false, true)
            ClaudeBox.deploy_tools!(state_rw)
            config_rw = ClaudeBox.create_sandbox_config(state_rw)
            @test haskey(config_rw.mounts, common)
            @test config_rw.mounts[common].host_path == common
            @test config_rw.mounts[common].type == Sandbox.MountType.ReadWrite
        end
    end

    @testset "Gemini Configuration Mounting" begin
        # Test with gemini mode enabled
        state_gemini = ClaudeBox.initialize_state(pwd(), String[], false, false, true, false, false)  # use_gemini = true
        ClaudeBox.setup_environment!(state_gemini)

        # Create sandbox config
        config_gemini = ClaudeBox.create_sandbox_config(state_gemini)

        # Verify that gemini_home_dir mount is included
        mounts_gemini = config_gemini.mounts
        @test haskey(mounts_gemini, "/root/.gemini")

        # Check if external .gemini directory exists
        external_gemini_dir = expanduser("~/.gemini")
        if isdir(external_gemini_dir)
            # The external directory should override the sandbox directory when using Gemini
            @test mounts_gemini["/root/.gemini"].host_path == external_gemini_dir
        else
            # Otherwise, should use the sandbox gemini_home_dir
            @test mounts_gemini["/root/.gemini"].host_path == state_gemini.gemini_home_dir
        end

        # Test with claude mode (gemini disabled)
        state_claude = ClaudeBox.initialize_state(pwd(), String[], false, false, false, false, false)  # use_gemini = false
        ClaudeBox.setup_environment!(state_claude)
        config_claude = ClaudeBox.create_sandbox_config(state_claude)
        mounts_claude = config_claude.mounts

        # When not using Gemini, external .gemini should NOT be mounted
        if isdir(external_gemini_dir)
            # The sandbox gemini_home_dir should still be mounted, but not the external one
            @test haskey(mounts_claude, "/root/.gemini")
            @test mounts_claude["/root/.gemini"].host_path == state_claude.gemini_home_dir
        else
            # If no external dir exists, should just have the sandbox dir
            @test haskey(mounts_claude, "/root/.gemini")
            @test mounts_claude["/root/.gemini"].host_path == state_claude.gemini_home_dir
        end

        # Verify environment variables for Gemini are included
        env = config_gemini.env
        @test haskey(env, "GOOGLE_API_KEY")
        @test haskey(env, "GEMINI_API_KEY")
    end

    @testset "OpenCode Configuration Mounting" begin
        # Test with opencode mode enabled
        state_opencode = ClaudeBox.initialize_state(pwd(), String[], false, false, false, true, false)  # use_opencode = true
        ClaudeBox.setup_environment!(state_opencode)

        # Create sandbox config
        config_opencode = ClaudeBox.create_sandbox_config(state_opencode)

        # Verify that opencode_home_dir mount is included
        mounts_opencode = config_opencode.mounts
        @test haskey(mounts_opencode, "/root/.opencode")

        # Check if external .opencode directory exists
        external_opencode_dir = expanduser("~/.opencode")
        if isdir(external_opencode_dir)
            # The external directory should override the sandbox directory when using OpenCode
            @test mounts_opencode["/root/.opencode"].host_path == external_opencode_dir
        else
            # Otherwise, should use the sandbox opencode_home_dir
            @test mounts_opencode["/root/.opencode"].host_path == state_opencode.opencode_home_dir
        end

        # Test with claude mode (opencode disabled)
        state_claude = ClaudeBox.initialize_state(pwd(), String[], false, false, false, false, false)  # use_opencode = false
        ClaudeBox.setup_environment!(state_claude)
        config_claude = ClaudeBox.create_sandbox_config(state_claude)
        mounts_claude = config_claude.mounts

        # When not using OpenCode, external .opencode should NOT be mounted
        if isdir(external_opencode_dir)
            # The sandbox opencode_home_dir should still be mounted, but not the external one
            @test haskey(mounts_claude, "/root/.opencode")
            @test mounts_claude["/root/.opencode"].host_path == state_claude.opencode_home_dir
        else
            # If no external dir exists, should just have the sandbox dir
            @test haskey(mounts_claude, "/root/.opencode")
            @test mounts_claude["/root/.opencode"].host_path == state_claude.opencode_home_dir
        end

        # Verify environment variables for OpenCode are included
        env = config_opencode.env
        @test haskey(env, "OPENAI_API_KEY")
        @test haskey(env, "GROQ_API_KEY")
        # OpenCode also uses these
        @test haskey(env, "ANTHROPIC_API_KEY")
        @test haskey(env, "GEMINI_API_KEY")
    end

    @testset "Codex Configuration Mounting" begin
        # Test with codex mode enabled
        state_codex = ClaudeBox.initialize_state(pwd(), String[], false, false, false, false, true)  # use_codex = true
        ClaudeBox.setup_environment!(state_codex)

        # Create sandbox config
        config_codex = ClaudeBox.create_sandbox_config(state_codex)

        # Verify that codex_home_dir mount is included
        mounts_codex = config_codex.mounts
        @test haskey(mounts_codex, "/root/.codex")

        # Check if external .codex directory exists
        external_codex_dir = expanduser("~/.codex")
        if isdir(external_codex_dir)
            # The external directory should override the sandbox directory when using Codex
            @test mounts_codex["/root/.codex"].host_path == external_codex_dir
        else
            # Otherwise, should use the sandbox codex_home_dir
            @test mounts_codex["/root/.codex"].host_path == state_codex.codex_home_dir
        end

        codex_root = mounts_codex["/root/.codex"].host_path
        codex_history_dir = ClaudeBox.codex_workspace_history_dir(codex_root, state_codex.work_dir)
        @test mounts_codex["/root/.codex/history.jsonl"].host_path == joinpath(codex_history_dir, "history.jsonl")
        @test mounts_codex["/root/.codex/sessions"].host_path == joinpath(codex_history_dir, "sessions")
        @test mounts_codex["/root/.codex/shell_snapshots"].host_path == joinpath(codex_history_dir, "shell_snapshots")

        # Test with claude mode (codex disabled)
        state_claude = ClaudeBox.initialize_state(pwd(), String[], false, false, false, false, false)  # use_codex = false
        ClaudeBox.setup_environment!(state_claude)
        config_claude = ClaudeBox.create_sandbox_config(state_claude)
        mounts_claude = config_claude.mounts

        # When not using Codex, external .codex should NOT be mounted
        if isdir(external_codex_dir)
            # The sandbox codex_home_dir should still be mounted, but not the external one
            @test haskey(mounts_claude, "/root/.codex")
            @test mounts_claude["/root/.codex"].host_path == state_claude.codex_home_dir
        else
            # If no external dir exists, should just have the sandbox dir
            @test haskey(mounts_claude, "/root/.codex")
            @test mounts_claude["/root/.codex"].host_path == state_claude.codex_home_dir
        end

        # Verify environment variables for Codex are included (uses OPENAI_API_KEY)
        env = config_codex.env
        @test haskey(env, "OPENAI_API_KEY")
    end

    @testset "Build Tools Installation" begin
        # Create a test state and set up environment
        state = ClaudeBox.initialize_state(pwd())
        ClaudeBox.setup_environment!(state)

        # Verify tools installed in build_tools_dir (only the ones actually installed by BB2 setup)
        @test isfile(joinpath(state.build_tools_dir, "bin", "rg"))
        @test isfile(joinpath(state.build_tools_dir, "bin", "python3"))
        @test isfile(joinpath(state.build_tools_dir, "bin", "less"))
        @test isfile(joinpath(state.build_tools_dir, "bin", "ps"))
        @test isfile(joinpath(state.build_tools_dir, "bin", "curl"))
        @test isfile(joinpath(state.build_tools_dir, "bin", "jq"))
        @test isfile(joinpath(state.build_tools_dir, "bin", "cmake"))
        @test isfile(joinpath(state.build_tools_dir, "bin", "rr"))
        @test isfile(joinpath(state.build_tools_dir, "bin", "gdb"))
        @test isfile(joinpath(state.build_tools_dir, "tools", "ld.lld"))

        # The Julia setup must have finished, or it is retried at every launch
        @test isfile(ClaudeBox.julia_setup_marker(state))
        @test dirname(ClaudeBox.julia_setup_marker(state)) == dirname(state.julia_dir)

        # Verify other tools
        @test isfile(joinpath(state.nodejs_dir, "bin", "node"))
        @test isfile(joinpath(state.gh_cli_dir, "bin", "gh"))

        # Verify BB2 toolchain directory exists and has content
        @test isdir(state.toolchain_dir)
        @test !isempty(readdir(state.toolchain_dir))

        # The same versions are reused, without deploying them again
        again = ClaudeBox.initialize_state(pwd())
        inodes(state) = [stat(getfield(state, f)).inode for f in (:nodejs_dir, :gh_cli_dir, :build_tools_dir, :toolchain_dir, :juliaup_dir)]
        ClaudeBox.deploy_tools!(again)
        @test inodes(again) == inodes(state)
        @test issubset(basename.([state.nodejs_dir, state.toolchain_dir]), ClaudeBox.tool_versions_in_use(state.tool_versions_prefix))

        # The toolchain provides Git, Make, GCC, Binutils, etc. through the BB2 toolchain
        # These are mounted at runtime in /opt/bb2-* directories in the sandbox
        output = IOBuffer()
        config = ClaudeBox.create_sandbox_config(state; stdout=output, stderr=output)
        # It would take precedence over the libraries that Julia and others come with
        @test !haskey(config.env, "LD_LIBRARY_PATH")
        # Programs need the toolchain's libstdc++, which is newer than that of the rootfs
        script = """
            cd /tmp
            printf '#include <iostream>\\nint main() { std::cout << 1.5 << std::endl; }' > a.cc
            g++ a.cc -o a && ./a && ldd ./a
            """
        ran = Sandbox.with_executor() do exe
            success(run(exe, config, ignorestatus(`/bin/bash -c $script`)))
        end
        output = String(take!(output))
        @test ran
        @test startswith(output, "1.5\n")
        @test contains(output, "libstdc++.so.6 => /opt/bb2-tools/")
    end

    @testset "CLI Command Validation" begin
        # This test validates that the CLI commands work correctly in the sandbox
        # It tests running --help to ensure the commands are properly formed

        # First, ensure the CLIs are installed
        state = ClaudeBox.initialize_state(pwd())
        ClaudeBox.setup_environment!(state)

        # After setup, all CLIs should be installed
        @test state.claude_installed == true
        @test state.gemini_installed == true
        @test state.opencode_installed == true
        @test state.codex_installed == true

        # Test 1: Claude with --help (use_gemini = false, use_opencode = false, use_codex = false)
        state_claude = ClaudeBox.initialize_state(pwd(), String[], false, false, false, false, false)
        ClaudeBox.deploy_tools!(state_claude)
        state_claude.claude_installed = true
        state_claude.gemini_installed = true
        state_claude.opencode_installed = true
        state_claude.codex_installed = true

        println("Testing claude command construction and execution...")
        claude_cmd = ClaudeBox.build_cli_command(state_claude, ["--help"]; use_full_path=true)
        println("  Command: $claude_cmd")

        # Capture output to verify the command works
        output = IOBuffer()
        config = ClaudeBox.create_sandbox_config(state_claude; stdout=output, stderr=output)

        claude_result = Sandbox.with_executor() do exe
            try
                run(exe, config, claude_cmd)

                # Check the output
                output_str = String(take!(output))
                @test !isempty(output_str)
                @test occursin("claude", lowercase(output_str)) || occursin("help", lowercase(output_str))

                println("✓ Claude command executed successfully")
                return true
            catch e
                println("✗ Claude command failed: $e")
                return false
            end
        end

        @test claude_result == true

        # Test 2: Gemini with --help (use_gemini = true)
        state_gemini = ClaudeBox.initialize_state(pwd(), String[], false, false, true, false, false)
        ClaudeBox.deploy_tools!(state_gemini)
        state_gemini.claude_installed = true
        state_gemini.gemini_installed = true
        state_gemini.opencode_installed = true
        state_gemini.codex_installed = true

        println("\nTesting gemini command construction and execution...")
        gemini_cmd = ClaudeBox.build_cli_command(state_gemini, ["--help"]; use_full_path=true)
        println("  Command: $gemini_cmd")

        # Capture output to verify the command works
        output = IOBuffer()
        config = ClaudeBox.create_sandbox_config(state_gemini; stdout=output, stderr=output)

        gemini_result = Sandbox.with_executor() do exe
            try
                run(exe, config, gemini_cmd)

                # Check the output
                output_str = String(take!(output))
                @test !isempty(output_str)
                @test occursin("gemini", lowercase(output_str)) || occursin("help", lowercase(output_str))

                println("✓ Gemini command executed successfully")
                return true
            catch e
                println("✗ Gemini command failed: $e")
                return false
            end
        end

        @test gemini_result == true

        # Test 3: OpenCode with --help (use_opencode = true)
        state_opencode = ClaudeBox.initialize_state(pwd(), String[], false, false, false, true, false)
        ClaudeBox.deploy_tools!(state_opencode)
        state_opencode.claude_installed = true
        state_opencode.gemini_installed = true
        state_opencode.opencode_installed = true
        state_opencode.codex_installed = true

        println("\nTesting opencode command construction and execution...")
        opencode_cmd = ClaudeBox.build_cli_command(state_opencode, ["--help"]; use_full_path=true)
        println("  Command: $opencode_cmd")

        # Capture output to verify the command works
        output = IOBuffer()
        config = ClaudeBox.create_sandbox_config(state_opencode; stdout=output, stderr=output)

        opencode_result = Sandbox.with_executor() do exe
            try
                run(exe, config, opencode_cmd)

                # Check the output
                output_str = String(take!(output))
                @test !isempty(output_str)
                @test occursin("opencode", lowercase(output_str)) || occursin("help", lowercase(output_str))

                println("✓ OpenCode command executed successfully")
                return true
            catch e
                println("✗ OpenCode command failed: $e")
                return false
            end
        end

        @test opencode_result == true

        # Test 4: Codex with --help (use_codex = true)
        state_codex = ClaudeBox.initialize_state(pwd(), String[], false, false, false, false, true)
        ClaudeBox.deploy_tools!(state_codex)
        state_codex.claude_installed = true
        state_codex.gemini_installed = true
        state_codex.opencode_installed = true
        state_codex.codex_installed = true

        println("\nTesting codex command construction and execution...")
        codex_cmd = ClaudeBox.build_cli_command(state_codex, ["--help"]; use_full_path=true)
        println("  Command: $codex_cmd")

        # Capture output to verify the command works
        output = IOBuffer()
        config = ClaudeBox.create_sandbox_config(state_codex; stdout=output, stderr=output)

        codex_result = Sandbox.with_executor() do exe
            try
                run(exe, config, codex_cmd)

                # Check the output
                output_str = String(take!(output))
                @test !isempty(output_str)
                @test occursin("codex", lowercase(output_str)) || occursin("help", lowercase(output_str))

                println("✓ Codex command executed successfully")
                return true
            catch e
                println("✗ Codex command failed: $e")
                return false
            end
        end

        @test codex_result == true

        # Test 5: Test with arguments passed through claude_args
        state_with_args = ClaudeBox.initialize_state(pwd(), ["--version"], false, false, true, false, false)
        ClaudeBox.deploy_tools!(state_with_args)
        state_with_args.claude_installed = true
        state_with_args.gemini_installed = true
        state_with_args.opencode_installed = true
        state_with_args.codex_installed = true

        println("\nTesting command with arguments from state...")
        args_cmd = ClaudeBox.build_cli_command(state_with_args; use_full_path=true)
        println("  Command: $args_cmd")

        # Capture output to verify the command works
        output = IOBuffer()
        config = ClaudeBox.create_sandbox_config(state_with_args; stdout=output, stderr=output)

        args_result = Sandbox.with_executor() do exe
            try
                run(exe, config, args_cmd)

                # Check the output
                output_str = String(take!(output))
                @test !isempty(output_str)
                # Should show version info
                @test occursin("version", lowercase(output_str)) || occursin("gemini", lowercase(output_str)) || occursin(r"\d+\.\d+\.\d+", output_str)

                println("✓ Command with args executed successfully")
                return true
            catch e
                println("✗ Command with args failed: $e")
                return false
            end
        end

        @test args_result == true

        # Test 6: Test our command construction logic
        # Verify that each CLI gets the right flags
        println("\nTesting command construction logic...")

        # Build commands and verify they have the right structure
        claude_test_cmd = ClaudeBox.build_cli_command(state_claude; use_full_path=false)
        gemini_test_cmd = ClaudeBox.build_cli_command(state_gemini; use_full_path=false)
        opencode_test_cmd = ClaudeBox.build_cli_command(state_opencode; use_full_path=false)
        codex_test_cmd = ClaudeBox.build_cli_command(state_codex; use_full_path=false)

        # Convert to strings to check content
        claude_str = string(claude_test_cmd)
        gemini_str = string(gemini_test_cmd)
        opencode_str = string(opencode_test_cmd)
        codex_str = string(codex_test_cmd)

        # Claude should have the flag
        @test occursin("--dangerously-skip-permissions", claude_str)

        # Gemini should NOT have the flag, but should have --yolo
        @test !occursin("--dangerously-skip-permissions", gemini_str)
        @test occursin("--yolo", gemini_str)

        # OpenCode should NOT have any special flags
        @test !occursin("--dangerously-skip-permissions", opencode_str)
        @test !occursin("--yolo", opencode_str)
        @test !occursin("--full-auto", opencode_str)

        # Codex should have --dangerously-bypass-approvals-and-sandbox
        @test !occursin("--dangerously-skip-permissions", codex_str)
        @test !occursin("--yolo", codex_str)
        @test occursin("--dangerously-bypass-approvals-and-sandbox", codex_str)

        println("✓ Command construction logic is correct")
    end
    else
        @info "Skipping environment setup tests in CI (requires JuliaHub authentication)"
    end  # if !IS_CI
end

println("\nAll tests passed!")
