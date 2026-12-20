# Heroku stack upgrade: heroku-22 → heroku-26 (Cedar generation)

## Why this needs more than `heroku stack:set`

`Logic::RunUndercover` shells out to the `git` CLI (blobless partial clone, sparse checkout, diff).
On the Cedar generation:

| Stack     | Ubuntu | `git` in run image (dynos) | `git` in build image | Status (Dec 2026) |
|-----------|--------|----------------------------|----------------------|-------------------|
| heroku-22 | 22.04  | yes                        | yes                  | deprecated        |
| heroku-24 | 24.04  | **no**                     | yes                  | available         |
| heroku-26 | 26.04  | **no**                     | yes                  | recommended       |

Source: `installed-packages-amd64.txt` in [heroku/base-images](https://github.com/heroku/base-images).
Builds would pass on heroku-24/26 (git is in the build image), but every `RunnerJob` would fail at
runtime with `Errno::ENOENT: git`.

## What this branch changes

| File | Purpose |
|------|---------|
| `Aptfile` | `git` vendored into the slug by `heroku-community/apt`, plus `libjitterentropy3-dev` (heroku-26 only, see below) |
| `.profile.d/git.sh` | Sets `GIT_TEMPLATE_DIR` for the vendored git at dyno boot |
| `lib/logic/run_undercover.rb` | Creates `.git/info` before writing `sparse-checkout`, so it doesn't depend on git templates |
| `bin/check_git` + `release:` in `Procfile` | Release phase fails the deploy if git is missing or `git-remote-https` can't load its libraries |
| `app.json` | Records the stack and buildpack order for review/staging apps created from the repo |

### Issues found while prototyping

1. **The apt buildpack only vendors the `git` .deb itself.** It resolves dependencies against the
   *build* image, where they are all installed. This works on heroku-24/26 only because git's runtime
   libraries (`libcurl3t64-gnutls`, `libpcre2-8-0`, `libexpat1`, `zlib1g`) are in the run images.
   `ldd` shows no missing libraries. Perl-based git commands won't work, but the app doesn't use any.
   The buildpack sets `GIT_EXEC_PATH` itself (since 2025-03).
2. **Missing git templates break the job.** The vendored git has `/usr/share/git-core/templates`
   compiled in, and that path isn't on the run image. `git init` warns and skips `.git/info`, so
   `File.write(".git/info/sparse-checkout")` raised `ENOENT`. Fixed in two places: by
   `.profile.d/git.sh`, and by `mkdir_p` in the app (covered by a new spec that runs with an empty
   `GIT_TEMPLATE_DIR`).
3. **rugged 1.9.6 fails to compile on heroku-26** (the build itself fails, at `bundle install`).
   Ubuntu 26.04's `libcrypto.pc` has `Libs.private: -l:libjitterentropy.a ...`, but `libssl-dev` doesn't
   pull in `libjitterentropy3-dev`. rugged links its vendored libgit2 using `pkg-config --static`,
   so the link fails with `cannot find -l:libjitterentropy.a`. Adding `libjitterentropy3-dev` to the Aptfile
   fixes it, and the apt buildpack's exported `LIBRARY_PATH` reaches `heroku/ruby`'s `bundle install`.
   - **heroku-24 doesn't have that package and doesn't need it. Remove the line if staging goes to heroku-24.**
   - Alternative that works on any stack: config var `CMAKE_FLAGS=-DUSE_HTTPS=OFF` (rugged loses its
     `:https` feature, which is unused because fetches go through the git CLI). It wasn't picked because
     a build-affecting config var is easy to lose.
4. Ruby 4.0.10 binaries exist for heroku-24 and heroku-26 (`heroku/ruby` v370 supports heroku-26).
   `libpq5` and `libssh2-1t64` are in the heroku-26 run image, so `pg` and `rugged` load fine.

### How it was verified (locally, with Docker)

Using the published `heroku/heroku:26-build` and `heroku/heroku:26` images:

1. Ran `heroku-buildpack-apt`'s `bin/compile` against this branch's `Aptfile` in the build image.
   Then installed Ruby 4.0.10 from the `heroku/ruby` S3 bucket and ran `bundle install --deployment`
   with the buildpack's exported env.
2. Unpacked `/app` into the run image as the `heroku` user with `HOME=/app` and sourced `.profile.d/*.sh`.
3. Ran `bin/check_git`, then the exact git sequence from `RunUndercover` against a public GitHub repo
   (partial clone, sparse checkout, checkout, `diff --numstat`). Then opened the result with rugged via
   `Undercover::Changeset.new(..., commits_only: true)`. Everything passed: git 2.53.0, rugged 1.9.6
   `[:threads, :https]`.
4. `bin/check_git` exits 1 on a bare `heroku/heroku:26` image (no git).
5. Full `bundle exec rake`: 340 examples, 0 failures, rubocop clean.

The git part was also verified on heroku-24 (git 2.43.0), without the jitterentropy line.

## Staging test plan

```sh
APP=undercover-ci-staging            # adjust

heroku stack -a $APP                 # confirm the current stack (expected: heroku-22)
heroku buildpacks -a $APP            # note the current buildpacks for rollback

heroku stack:set heroku-26 -a $APP
heroku buildpacks:clear -a $APP
heroku buildpacks:add heroku-community/apt -a $APP
heroku buildpacks:add heroku/ruby -a $APP

git push https://git.heroku.com/$APP.git claude/clever-curie-bqnsut:main   # or :master
```

Things to check:

- [ ] The build log shows `Installing git_…`, `Installing libjitterentropy3-dev_…` and `Setting GIT_EXEC_PATH`,
      and `bundle install` compiles rugged.
- [ ] The release phase prints `check_git: ok`.
- [ ] `heroku run -a $APP 'which git && git --version && echo $GIT_TEMPLATE_DIR'` →
      `/app/.apt/usr/bin/git`, 2.53.x, `/app/.apt/usr/share/git-core/templates`.
- [ ] Upload coverage for a test PR (e.g. `twitchy-tortoise/undercover-test`) with `--url` pointing at staging.
      The sidekiq-runner logs should show `clone_repo took …s` / `checkout took …s` and a completed check run.
- [ ] Try a PR from a fork, which takes the `refs/pull/N/head` path.
- [ ] Compare the slug size against production (expect about +25 MB from `.apt`).

Rollback: `heroku stack:set heroku-22 -a $APP`, restore the previous buildpacks, then redeploy the
previous commit. A stack change only takes effect on the next build.

## Not chosen: Fir generation

Fir builds use Cloud Native Buildpacks, and the run image has no git either. The equivalent there is
`heroku/deb-packages` with a `project.toml` (`[com.heroku.buildpacks.deb-packages] install = ["git"]`).
That one does resolve dependencies against the run image. But moving to Fir is a platform migration
(new space, different dyno and add-on features), which is much bigger than a stack bump.
`heroku-community/apt` is Cedar-only.
