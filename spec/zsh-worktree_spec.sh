# shellcheck shell=bash disable=all
# wtree uses zsh-only syntax (${(@f)} splitting, $+commands), which is why this
# suite runs under shellspec's zsh mode rather than bats.
Describe 'zsh-worktree.plugin.zsh'
  Include ./zsh-worktree.plugin.zsh

  # Restrict PATH so a real fzf on the developer's machine cannot leak into a
  # test that did not ask for one.
  BASE_PATH="/usr/bin:/bin"

  # pwd -P: on macOS mktemp hands back a path under /var, which is a symlink to
  # /private/var. git resolves it, so an unresolved TMPROOT never compares equal.
  setup() { TMPROOT="$(builtin cd "$(mktemp -d)" && pwd -P)"; PATH="$BASE_PATH"; hash -r; }
  cleanup() { rm -rf "$TMPROOT"; builtin cd "$SHELLSPEC_PROJECT_ROOT"; }
  BeforeEach 'setup'
  AfterEach 'cleanup'

  fake_fzf() {
    # $1: the line fzf should "select".
    mkdir -p "$TMPROOT/bin"
    cat > "$TMPROOT/bin/fzf" <<EOF
#!/bin/sh
cat >/dev/null
echo "$1"
EOF
    chmod +x "$TMPROOT/bin/fzf"
    PATH="$TMPROOT/bin:$BASE_PATH"
    hash -r
  }

  fake_fzf_cancel() {
    mkdir -p "$TMPROOT/bin"
    printf '#!/bin/sh\ncat >/dev/null\nexit 130\n' > "$TMPROOT/bin/fzf"
    chmod +x "$TMPROOT/bin/fzf"
    PATH="$TMPROOT/bin:$BASE_PATH"
    hash -r
  }

  fake_fzf_from_input() {
    mkdir -p "$TMPROOT/bin"
    # Select an actual input row so the test detects corruption before fzf.
    printf '#!/bin/sh\nsed -n "2p"\n' > "$TMPROOT/bin/fzf"
    chmod +x "$TMPROOT/bin/fzf"
    PATH="$TMPROOT/bin:$BASE_PATH"
    hash -r
  }

  Describe 'worktree discovery'
    # Restrict PATH inside each probe so even a system fzf cannot run.
    discovery_fixture() {
      mkdir -p "$TMPROOT/bin" "$TMPROOT/one" "$TMPROOT/two"
      export DISCOVERY_ROOT="$TMPROOT" LIST_RC="$2"
      : > "$TMPROOT/records"
      if (( $1 >= 1 )); then printf 'worktree %s\n\n' "$TMPROOT/one" >> "$TMPROOT/records"; fi
      if (( $1 >= 2 )); then printf 'worktree %s\n\n' "$TMPROOT/two" >> "$TMPROOT/records"; fi
      cat > "$TMPROOT/bin/git" <<'EOF'
#!/bin/sh
case "$1" in
  rev-parse) exit 0 ;;
  worktree) /bin/cat "$DISCOVERY_ROOT/records"; exit "$LIST_RC" ;;
  *) exit 127 ;;
esac
EOF
      if [[ "$3" == awk ]]; then
        printf '%s\n' '#!/bin/sh' '/bin/cat >/dev/null' 'echo "$DISCOVERY_ROOT/one"' 'exit 3' > "$TMPROOT/bin/awk"
        chmod +x "$TMPROOT/bin/awk" || return
      else
        ln -s "$(command -v awk)" "$TMPROOT/bin/awk" || return
      fi
      if [[ "$3" == fzf ]]; then
        printf '%s\n' '#!/bin/sh' ': > "$DISCOVERY_ROOT/picked"' > "$TMPROOT/bin/fzf"
        chmod +x "$TMPROOT/bin/fzf" || return
      fi
      chmod +x "$TMPROOT/bin/git"
    }

    failed_discovery() {
      discovery_fixture "$@" || return
      local PATH="$TMPROOT/bin" start="$PWD" rc=0
      local initial_pipefail=${options[pipefail]-}
      worktree_list > "$TMPROOT/out" || rc=$?
      print -r -- "list=$rc"
      rc=0
      wtree </dev/null || rc=$?
      print -r -- "wtree=$rc"
      [[ ! -s "$TMPROOT/out" && ${options[pipefail]-} == "$initial_pipefail" &&
         "$PWD" == "$start" && ! -e "$TMPROOT/picked" ]]
    }

    It 'distinguishes an empty successful listing from failure'
      run_it() {
        discovery_fixture 0 0 none || return
        local PATH="$TMPROOT/bin"
        worktree_list || return 2
        wtree
      }
      When call run_it
      The status should equal 1
      The output should equal ''
      The stderr should equal 'wtree: no worktrees found'
    End

    Parameters
      0 128 none
      1 128 none
      2 128 none
      2 128 fzf
      1 0 awk
    End
    It "rejects incomplete discovery ($1 records, git $2, $3)"
      When call failed_discovery "$@"
      The status should be success
      The output should equal "list=2
wtree=1"
      The stderr should equal 'wtree: failed to list worktrees'
    End
  End

  Describe 'worktree_list'
    It 'fails outside a git repository'
      run_it() { builtin cd "$TMPROOT"; worktree_list; }
      When call run_it
      The status should be failure
    End

    It 'lists the main checkout'
      run_it() {
        mkdir -p "$TMPROOT/repo" && builtin cd "$TMPROOT/repo"
        git init -q
        worktree_list
      }
      When call run_it
      The output should include "$TMPROOT/repo"
    End

    # The obvious `awk '{print $2}'` truncates any worktree path containing a
    # space, which on macOS is not hypothetical.
    It 'handles a worktree path containing spaces'
      run_it() {
        mkdir -p "$TMPROOT/my repo" && builtin cd "$TMPROOT/my repo"
        git init -q
        worktree_list
      }
      When call run_it
      The output should include "$TMPROOT/my repo"
    End

    It 'excludes a missing locked worktree but keeps an available locked worktree'
      run_it() {
        git init -q "$TMPROOT/repo"
        git -C "$TMPROOT/repo" -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m init
        git -C "$TMPROOT/repo" worktree add -q "$TMPROOT/available worktree" -b available
        git -C "$TMPROOT/repo" worktree lock "$TMPROOT/available worktree"
        git -C "$TMPROOT/repo" worktree add -q "$TMPROOT/missing worktree" -b missing
        git -C "$TMPROOT/repo" worktree lock "$TMPROOT/missing worktree"
        mv "$TMPROOT/missing worktree" "$TMPROOT/moved worktree"
        builtin cd "$TMPROOT/repo"
        worktree_list
      }
      When call run_it
      The status should be success
      The output should equal "$(printf '%s\n%s' "$TMPROOT/repo" "$TMPROOT/available worktree")"
    End

    It 'excludes bare and prunable entries while retaining valid linked worktrees'
      run_it() {
        git init -q "$TMPROOT/seed"
        git -C "$TMPROOT/seed" -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m init
        git clone -q --bare "$TMPROOT/seed" "$TMPROOT/bare repo"
        git --git-dir="$TMPROOT/bare repo" worktree add -q "$TMPROOT/valid one" -b valid-one
        git --git-dir="$TMPROOT/bare repo" worktree add -q "$TMPROOT/valid-two" -b valid-two
        git --git-dir="$TMPROOT/bare repo" worktree add -q "$TMPROOT/stale" -b stale
        rm -rf "$TMPROOT/stale"
        builtin cd "$TMPROOT/valid one"
        worktree_list
      }
      When call run_it
      The status should be success
      The output should equal "$(printf '%s\n%s' "$TMPROOT/valid one" "$TMPROOT/valid-two")"
    End
  End

  Describe 'wtree'
    It 'errors outside a git repository'
      run_it() { builtin cd "$TMPROOT"; wtree; }
      When call run_it
      The status should be failure
      The stderr should include 'not inside a git repository'
    End

    It 'cds straight there when there is only one worktree'
      run_it() {
        mkdir -p "$TMPROOT/repo" && builtin cd "$TMPROOT/repo"
        git init -q
        mkdir -p sub && builtin cd sub
        wtree
        print -r -- "$PWD"
      }
      When call run_it
      The output should equal "$TMPROOT/repo"
    End

    It 'cds to the worktree fzf selected'
      run_it() {
        mkdir -p "$TMPROOT/repo" && builtin cd "$TMPROOT/repo"
        git init -q
        git -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
        git worktree add -q "$TMPROOT/wt-feature" -b feature
        fake_fzf "$TMPROOT/wt-feature"
        wtree
        print -r -- "$PWD"
      }
      When call run_it
      The output should equal "$TMPROOT/wt-feature"
    End

    It 'preserves literal backslash sequences in picker input'
      run_it() {
        mkdir -p "$TMPROOT/repo" && builtin cd "$TMPROOT/repo"
        git init -q
        git -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
        git worktree add -q "$TMPROOT/wt\\nfeature" -b feature
        fake_fzf_from_input
        wtree || return
        print -r -- "$PWD"
      }
      When call run_it
      The status should be success
      The output should equal "$TMPROOT/wt\\nfeature"
    End

    It 'preserves spaces in picker input with SH_WORD_SPLIT enabled'
      run_it() {
        mkdir -p "$TMPROOT/repo" && builtin cd "$TMPROOT/repo"
        git init -q
        git -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
        local target="$TMPROOT/wt 'feature' [*]\\n"
        git worktree add -q "$target" -b feature
        fake_fzf_from_input
        setopt localoptions shwordsplit
        wtree || return
        print -r -- "$PWD"
      }
      When call run_it
      The status should be success
      The output should equal "$TMPROOT/wt 'feature' [*]\\n"
    End

    It 'stays put when the picker is cancelled'
      run_it() {
        mkdir -p "$TMPROOT/repo" && builtin cd "$TMPROOT/repo"
        git init -q
        git -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
        git worktree add -q "$TMPROOT/wt-feature" -b feature
        fake_fzf_cancel
        # Capture wtree's own status: run_it would otherwise report the status
        # of the trailing print, which is always 0.
        wtree; local rc=$?
        print -r -- "$PWD"
        return $rc
      }
      When call run_it
      The output should equal "$TMPROOT/repo"
      The status should be failure
    End
  End
  Describe 'empty picker results'
    It 'returns failure without changing directory when fzf succeeds without a choice'
      run_it() {
        mkdir -p "$TMPROOT/repo"
        builtin cd "$TMPROOT/repo"
        git init -q
        git -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m init
        git worktree add -q "$TMPROOT/other" -b other
        fake_fzf ''
        wtree
        local rc=$?
        print -r -- "$PWD"
        return $rc
      }
      When call run_it
      The status should be failure
      The output should equal "$TMPROOT/repo"
    End
  End

End
