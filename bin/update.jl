#!/usr/bin/env julia
# Usage: julia --project bin/update.jl <RecipeName> <new-version> [--dry-run] [--context=<ref>]
#
# Example:
#   julia --project bin/update.jl Zstd 1.5.7 --dry-run
#   julia --project bin/update.jl Zstd 1.5.7 --context=https://github.com/JuliaLang/SecurityAdvisories.jl/pull/123
#
# Exits 0 when the update was proposed (or already is) and also when it was
# declined as something Urdarbrunnr cannot do automatically, which is
# reported as a warning; a nonzero exit means something broke.

using Urdarbrunnr

# Report to the workflow run's summary page and as an annotation, when in GitHub Actions
function report(level, headline, detail="")
    haskey(ENV, "GITHUB_STEP_SUMMARY") && open(ENV["GITHUB_STEP_SUMMARY"], "a") do io
        println(io, "### ", headline, "\n")
        isempty(detail) || println(io, detail, "\n")
    end
    if haskey(ENV, "GITHUB_ACTIONS")
        escape(s) = replace(s, "%" => "%25", "\r" => "%0D", "\n" => "%0A")
        message = isempty(detail) ? headline : first(split(detail, '\n'))
        println("::$level title=$(replace(escape(headline), "," => "%2C", ":" => "%3A"))::$(escape(message))")
    end
end

function main(args)
    dry_run = false
    context = nothing
    positional = String[]
    for arg in args
        if arg == "--dry-run"
            dry_run = true
        elseif startswith(arg, "--context=")
            context = chopprefix(arg, "--context=")
        else
            push!(positional, arg)
        end
    end
    if length(positional) != 2
        println(stderr, "usage: update.jl <RecipeName> <new-version> [--dry-run] [--context=<ref>]")
        return 1
    end
    name, version = positional
    what = "$name to $version"
    try
        result = create_update_pr(name, version; dry_run, context)
        if result.status === :dry_run
            report("notice", "Dry run: $what can be updated", "See the diff in the log; nothing was pushed.")
        elseif result.status === :exists
            report("notice", "Already proposed: $what", result.url)
        else
            verb = result.status === :opened ? "Opened" : "Updated"
            report("notice", "$verb a pull request updating $what", result.url)
        end
        return 0
    catch err
        if err isa Declined
            println(stderr, "Declined: ", err.msg)
            report("warning", "Declined: $what needs a person", err.msg)
            return 0
        end
        report("error", "Failed to update $what", sprint(showerror, err))
        rethrow()
    end
end

exit(main(ARGS))
