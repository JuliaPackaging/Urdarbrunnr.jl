const UPSTREAM = "JuliaPackaging/Yggdrasil"

git(root, args...) = run(`git -C $root $(collect(args))`)
git_ok(root, args...) = success(pipeline(`git -C $root $(collect(args))`; stdout=devnull, stderr=devnull))
git_read(root, args...) = readchomp(`git -C $root $(collect(args))`)

"""
    ensure_clone!() -> String

Make sure an up-to-date checkout of JuliaPackaging/Yggdrasil exists and
return its path (`\$YGGDRASIL_CLONE`, defaulting to
`~/.urdarbrunnr/Yggdrasil`). Uses a blobless partial clone since
Yggdrasil's history is large and we only ever touch one recipe.
"""
function ensure_clone!()
    dir = get(ENV, "YGGDRASIL_CLONE", joinpath(homedir(), ".urdarbrunnr", "Yggdrasil"))
    if !isdir(joinpath(dir, ".git"))
        mkpath(dirname(dir))
        run(`git clone --quiet --filter=blob:none https://github.com/$UPSTREAM.git $dir`)
    else
        git(dir, "fetch", "--quiet", "origin", "master")
    end
    return dir
end

"""
    recipe_project(root) -> String

The environment recipes get evaluated in: `\$URDARBRUNNR_RECIPE_PROJECT` if
set, and otherwise the very one Yggdrasil's own CI builds them with
(`.ci/bb1_project` in the checkout at `root`), instantiated and checked to
load BinaryBuilder — so that a recipe failing to evaluate in it afterwards is
the recipe's own doing.
Using Yggdrasil's pinned BinaryBuilder means a recipe validates here exactly
when it would there; it is recorded for the Julia version named in its
manifest, which is the one Urdarbrunnr should be run with.
"""
function recipe_project(root::AbstractString)
    project = get(ENV, "URDARBRUNNR_RECIPE_PROJECT", joinpath(root, ".ci", "bb1_project"))
    isfile(joinpath(project, "Project.toml")) ||
        error("no environment to evaluate recipes in at $project; set URDARBRUNNR_RECIPE_PROJECT")
    run(addenv(`$(Base.julia_cmd()) --project=$project --startup-file=no -e "import Pkg; Pkg.instantiate(); using BinaryBuilder"`,
               "JULIA_LOAD_PATH" => nothing, "JULIA_PROJECT" => nothing))
    return project
end

"""
    find_recipe(root, name, [requested]) -> String

Locate the `build_tarballs.jl` of the recipe called `name` (with or without
a `_jll` suffix, matched case-insensitively) under `root`, either directly
in its letter's directory (`Z/Zstd`) or grouped with its relatives one level
further down (`N/NodeJS/NodeJS_20`).

Recipes kept as one directory per release series (`O/OpenSSL/OpenSSL@3.5`)
are matched to the `requested` version: the series must be a prefix of it,
since moving to a new series takes a new recipe. Declines if the recipe
doesn't exist or cannot be told apart.
"""
function find_recipe(root::AbstractString, name::AbstractString,
                     requested::Union{RequestedVersion,Nothing}=nothing)
    # Always scan rather than probing an exact path: this both handles
    # case-insensitive matching and returns the on-disk casing of the path
    # even on case-insensitive filesystems.
    name = chopsuffix(lowercase(strip(name)), "_jll")
    exact = String[]
    series = Pair{String,String}[]  # series => recipe
    function consider(dir)
        recipe = joinpath(dir, "build_tarballs.jl")
        isfile(recipe) || return
        base = lowercase(basename(dir))
        if base == name
            push!(exact, recipe)
        elseif startswith(base, name * "@")
            push!(series, chopprefix(base, name * "@") => recipe)
        end
    end
    subdirs(dir) = filter!(d -> isdir(d) && !startswith(basename(d), "."), readdir(dir; join=true))
    for shard in subdirs(root), dir in subdirs(shard)
        consider(dir)
        foreach(consider, subdirs(dir))
    end

    length(exact) == 1 && return only(exact)
    length(exact) > 1 && decline("multiple recipes match $name: $(join(exact, ", "))")
    isempty(series) && decline("no recipe named $name found under $root")
    available = join(sort!(["@" * first(s) for s in series]), ", ")
    requested === nothing &&
        decline("$name has a recipe per release series ($available); a version is needed to pick one")
    # The longest series that the requested version belongs to
    within(s) = startswith(requested.raw * ".", s * ".")
    matching = sort!(filter(within ∘ first, series); by=length ∘ first)
    isempty(matching) &&
        decline("$name has a recipe per release series ($available), none of which $requested " *
                "belongs to; a new series takes a new recipe")
    return last(last(matching))
end

"""
    check_same_series(recipe_path, current, requested)

Decline an update across major versions for a recipe whose name carries its
current major version (`Qt5Base`, `NodeJS_20`, `Soup3`): such a recipe is
dedicated to that major version, with the next one built by a sibling.
"""
function check_same_series(recipe_path::AbstractString, current::VersionNumber, requested::RequestedVersion)
    name = first(split(basename(dirname(abspath(recipe_path))), '@'))
    requested.version.major == current.major && return
    any(m -> m.match == string(current.major), eachmatch(r"\d+", name)) || return
    decline("$name is the recipe for version $(current.major) (currently $current); " *
            "the requested $requested belongs to a different major version")
end

"""
    workflow_provenance() -> String

When running inside a GitHub Actions workflow, a Markdown sentence linking
to the run and crediting whoever triggered it, built from the default
`GITHUB_*` environment variables; empty when not running in Actions.
"""
function workflow_provenance()
    haskey(ENV, "GITHUB_RUN_ID") && haskey(ENV, "GITHUB_REPOSITORY") || return ""
    server = get(ENV, "GITHUB_SERVER_URL", "https://github.com")
    url = "$server/$(ENV["GITHUB_REPOSITORY"])/actions/runs/$(ENV["GITHUB_RUN_ID"])"
    actor = haskey(ENV, "GITHUB_ACTOR") ? ", triggered by @$(ENV["GITHUB_ACTOR"])" : ""
    return "\nCreated by [this workflow run]($url)$actor.\n"
end

"""
    is_security_advisories_pr(ref) -> Bool

Whether `ref` is the URL of a JuliaLang/SecurityAdvisories.jl pull request.
"""
is_security_advisories_pr(ref::AbstractString) =
    occursin(r"^https://github\.com/JuliaLang/SecurityAdvisories\.jl/pull/\d+/?$"i, strip(ref))
is_security_advisories_pr(::Nothing) = false

"The branch an update of the recipe at `recipe_path` is proposed from."
branch_name(recipe_path::AbstractString) =
    "urdarbrunnr/" * replace(lowercase(basename(dirname(abspath(recipe_path)))), r"[^a-z0-9._-]+" => "-")

"""
    open_pull_request(fork_owner, branch) -> Union{Nothing, @NamedTuple{number::Int, url::String, title::String}}

The open pull request against Yggdrasil from the fork's `branch`, if any.
"""
function open_pull_request(fork_owner::AbstractString, branch::AbstractString)
    # `gh pr list --head` cannot filter by the fork's owner, but the REST API can
    prs = JSON.parse(readchomp(`gh api -X GET repos/$UPSTREAM/pulls -f head=$fork_owner:$branch -f state=open`))
    isempty(prs) && return nothing
    pr = first(prs)
    return (; number=Int(pr["number"]), url=String(pr["html_url"]), title=String(pr["title"]))
end

"Whether a pull request `title` already proposes the `requested` version."
proposes(title::AbstractString, requested::RequestedVersion) =
    occursin(Regex("(?<![\\d.])v?\\Q$(requested.raw)\\E(?![\\d.]*\\d)"), title)

"""
    fork_base(root, recipe_path, fork_url) -> Union{Nothing,String}

A commit to build the update on that the fork at `fork_url` already has, if
doing so proposes the very same change: the newest commit the fork's default
branch shares with Yggdrasil's, so long as the recipe's directory has not
changed since. `nothing` if the fork is up to date (or unreachable) or the
recipe has moved on.
"""
function fork_base(root::AbstractString, recipe_path::AbstractString, fork_url::AbstractString)
    git_ok(root, "fetch", "--quiet", fork_url, "HEAD") || return nothing
    base = git_read(root, "merge-base", "FETCH_HEAD", "origin/master")
    base == git_read(root, "rev-parse", "origin/master") && return nothing
    dir = relpath(dirname(abspath(recipe_path)), abspath(root))
    git_ok(root, "diff", "--quiet", base, "origin/master", "--", dir) || return nothing
    return base
end

"""
    create_update_pr(name, requested; dry_run=false, context=nothing)
        -> (; status, url, name, old_version, new_version)

The full pipeline: update the recipe for `name` to the `requested` version
(a [`RequestedVersion`](@ref), `VersionNumber`, or string), commit it on a
branch, push that branch to the bot's fork (`\$YGGDRASIL_FORK`, an
`owner/repo` slug), and open a PR against JuliaPackaging/Yggdrasil — or
update the one already open from that branch for an older version. The
`status` is `:opened`, `:updated`, `:exists` (that PR is already open, so
nothing was done), or `:dry_run`. Throws [`Declined`](@ref) when the update
cannot be made automatically.

The commit author defaults to git's own configuration; set
`\$NORN_GIT_NAME`/`\$NORN_GIT_EMAIL` to override it. Authentication is
delegated entirely to `gh`: set `GH_TOKEN` to the bot account's token (and
run `gh auth setup-git`) so both the push and the PR creation act as the bot.

When `context` is provided, `Ref \$context` is appended to the pull
request's body; and when it is the URL of a `SecurityAdvisories` pull
request, norn-bot goes back and comments a link to the newly created
Yggdrasil pull request on it.

With `dry_run=true`, stops after applying the update: prints the diff and
restores the working tree.
"""
create_update_pr(name::AbstractString, requested::Union{AbstractString,VersionNumber}; kw...) =
    create_update_pr(name, RequestedVersion(requested); kw...)
function create_update_pr(name::AbstractString, requested::RequestedVersion;
                          dry_run::Bool=false,
                          context::Union{Nothing,AbstractString}=nothing)
    if context !== nothing && isempty(strip(context))
        context = nothing
    end
    root = ensure_clone!()
    git(root, "checkout", "--quiet", "--force", "--detach", "origin/master")
    recipe_path = find_recipe(root, name, requested)
    relative = relpath(recipe_path, root)
    branch = branch_name(recipe_path)
    current = version_spec(read(recipe_path, String); path=relative).current
    check_same_series(recipe_path, current, requested)
    # Decline what the recipe's text alone rules out before evaluating anything
    bump_version(read(recipe_path, String), requested; path=relative)

    fork = fork_owner = existing = nothing
    if !dry_run
        fork = get(ENV, "YGGDRASIL_FORK") do
            error("no fork configured: set YGGDRASIL_FORK to the bot's owner/repo slug")
        end
        fork_owner = first(split(fork, '/'))
        existing = open_pull_request(fork_owner, branch)
        if existing !== nothing && proposes(existing.title, requested)
            @info "$(existing.url) already proposes this update"
            return (; status=:exists, existing.url, name=String(name), old_version=current, new_version=requested.version)
        end
    end

    @info "Updating $relative: $current → $requested"
    project = recipe_project(root)
    update = update_recipe!(recipe_path, requested; metadata=path -> recipe_metadata(path; project))
    updated_text = read(recipe_path, String)
    restore() = git(root, "checkout", "--quiet", "--force", "--detach", "origin/master")

    if dry_run
        run(pipeline(`git -C $root --no-pager diff`, stdout))
        restore()
        return (; status=:dry_run, url=nothing, update...)
    end

    title = "[$(update.name)] Update to v$requested"
    body = """
    Update $(update.name) from v$(update.old_version) to v$requested.

    This pull request was generated automatically by [Urdarbrunnr](https://github.com/JuliaPackaging/Urdarbrunnr.jl).
    """ * workflow_provenance()
    if context !== nothing
        body *= "\nRef $context\n"
    end
    author = String[]
    haskey(ENV, "NORN_GIT_NAME") && append!(author, ["-c", "user.name=$(ENV["NORN_GIT_NAME"])"])
    haskey(ENV, "NORN_GIT_EMAIL") && append!(author, ["-c", "user.email=$(ENV["NORN_GIT_EMAIL"])"])
    function commit_and_push(base)
        git(root, "checkout", "--quiet", "--force", "-B", branch, base)
        write(recipe_path, updated_text)
        git(root, author..., "commit", "--quiet", "--all", "--message", title)
        return success(`git -C $root push --force https://github.com/$fork.git $branch:$branch`)
    end
    try
        if !commit_and_push("origin/master")
            # A fork that has fallen behind Yggdrasil refuses branches carrying
            # the workflow changes it has not seen yet, unless the token may
            # write workflows. The fork's own history has none to refuse.
            base = fork_base(root, recipe_path, "https://github.com/$fork.git")
            base === nothing && error("could not push $branch to $fork (see git's output above)")
            @warn "Could not push $branch on top of Yggdrasil's master; " *
                  "building it on the newest commit that $fork has instead" base
            commit_and_push(base) || error("could not push $branch to $fork (see git's output above)")
            body *= "\nThis branch is built on an older commit of Yggdrasil's `master` ($(base[1:10])), the newest " *
                    "that the bot's fork could receive. The recipe has not changed since; update the branch " *
                    "if anything else needs to be current.\n"
        end
    finally
        restore()
    end

    if existing === nothing
        url = readchomp(`gh pr create --repo $UPSTREAM --head $fork_owner:$branch
                         --title $title --body $body`)
        status = :opened
        @info "Opened $url"
    else
        # Through REST, since `gh pr edit` uses GraphQL queries that need the read:org scope
        run(`gh api -X PATCH repos/$UPSTREAM/pulls/$(existing.number) -f title=$title -f body=$body --silent`)
        url = existing.url
        status = :updated
        @info "Updated $url (was: $(existing.title))"
    end

    if is_security_advisories_pr(context)
        # The Yggdrasil PR was successfully created; link it back on the
        # advisory PR. A failure here shouldn't fail the whole update.
        verb = status === :opened ? "Opened" : "Updated"
        try
            run(`gh pr comment $(strip(context)) --body $("$verb $url updating $(update.name) to v$requested.")`)
        catch err
            @warn "could not comment on $context" err
        end
    end
    return (; status, url, update...)
end
