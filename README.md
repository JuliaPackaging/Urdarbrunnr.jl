# Urdarbrunnr

A simple set of tooling and a GitHub action to enable simple and automatic Yggdrasil patches for recipes that are easy to update.

```
julia --project bin/update.jl <RecipeName> <new-version> [--dry-run] [--context=<ref>]
```

or dispatch the [Update recipe](.github/workflows/update-recipe.yml) workflow with the same inputs, which opens the pull request as [norn-bot](https://github.com/norn-bot).

## How a recipe is updated

Urdarbrunnr does not try to understand how a `build_tarballs.jl` turns its version into sources. It asks the recipe, by running it with BinaryBuilder's `--meta-json` in Yggdrasil's own build environment (`.ci/bb1_project`):

1. Evaluate the recipe as it stands to learn its sources.
2. Rewrite the version in the recipe's text and evaluate it again to learn where the sources of the new version come from.
3. Download each source that moved and replace its hash; for a `GitSource`, find the new version's tag by the naming scheme of the tag the recipe currently builds.
4. Evaluate the result once more to check it reports the new version and hashes.

The recipe's text is only edited in two ways: the version, and the hashes. The version must be a literal, written as any of

```julia
version = v"1.5.6"

version_string = "2.41"                 # for versions like upstream's 2.41
version = VersionNumber(version_string)

upstream_version = "1.2.15.3"           # for versions with more to them
version = v"1.2.15"                     # than a VersionNumber holds
```

and each hash must be a literal in the recipe itself. How the URLs are put together (interpolation, helper variables, mirror lists) does not matter. Recipes are found by name in their letter's directory (`Z/Zstd`) or one level further down (`N/NodeJS/NodeJS_20`), and a recipe kept per release series (`O/OpenSSL/OpenSSL@3.5`) is picked by the requested version.

## Outcomes

| Outcome | Workflow run | |
|---|---|---|
| Proposed | succeeds | A pull request was opened, or the one already open from the recipe's branch was moved to the new version |
| Already proposed | succeeds | The pull request for this version is already open; nothing is done |
| Declined | succeeds, with a warning | The update needs a person; the run's summary says why |
| Failed | fails | Something is broken here: the build environment, pushing, or talking to GitHub |

An update is declined, rather than attempted wrongly, when:

* there is no such recipe, or it is already at (or past) the requested version;
* the requested version is not a version number (a commit hash, say), or the recipe has nowhere to write it in full;
* the recipe is dedicated to another major version (`Qt5Base` will not become Qt 6) or release series;
* the recipe does not evaluate, before or after its version is rewritten;
* the version is computed, set in an included file, or baked into a URL as a literal, so that bumping it moves no source;
* a hash is not a literal in the recipe;
* upstream does not serve the new version's source from the recipe's URL, or has no tag for it in the current tag's naming scheme.

## Setup

The workflow needs a `NORN_BOT_TOKEN` secret: a token for the bot account that can push to its fork of Yggdrasil and open pull requests. Give it the `workflow` scope, too. Without it GitHub rejects any branch that carries workflow changes the fork has not seen, which is every branch built on Yggdrasil's `master` once the fork falls behind. Urdarbrunnr then falls back to building the update on the newest commit the fork does have, which is only possible while the recipe's directory has not changed since.
