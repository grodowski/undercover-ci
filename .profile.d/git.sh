# Sourced at dyno boot, after the apt buildpack's 000_apt.sh (which sets PATH and GIT_EXEC_PATH).
# The apt-installed git has /usr/share/git-core/templates compiled in, which isn't on the Heroku-24+
# run image, so `git init` would warn and skip creating .git/info and the default hooks dir.
if [ -d "$HOME/.apt/usr/share/git-core/templates" ]; then
  export GIT_TEMPLATE_DIR="$HOME/.apt/usr/share/git-core/templates"
fi
