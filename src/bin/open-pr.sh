#!/bin/sh
# open-pr runtime CLI — the deterministic half of the plugin.
#
# The prompt files under src/ decide WHAT to review and WHAT to say; this script
# performs every vendor/git mechanic they used to spell out: fetching PR context,
# checking out the PR head, gating the tree against the head SHA, confirming line
# numbers, and posting through each vendor's own publish flow.
#
# Contract:
#   - usage() below is the single source for subcommands, options and exit codes;
#     src/core/cli.md mirrors it (scripts/cli_doc.py --write regenerates the copy).
#   - stdout is data, stderr is diagnostics; exit codes are part of the interface.
#   - PR content (title/body/diff/comments) passes through as DATA only — this
#     script never evaluates or expands it. All request payloads travel via files
#     or jq-built JSON, never through shell interpolation.
#
# Dependencies: git, jq, curl, and the vendor CLI the target uses (gh or glab).
set -eu

err() { printf '%s\n' "$*" >&2; }
die() { code="$1"; shift; err "$*"; exit "$code"; }
INSTALL="Install it and call the run again — jq: winget install jqlang.jq (Windows) / brew install jq (macOS) / apt install jq (Debian-Ubuntu); gh: https://cli.github.com; glab: https://gitlab.com/gitlab-org/cli."
need() {
    command -v "$1" >/dev/null 2>&1 && return 0
    die 1 "open-pr.sh: required tool missing: $1. $INSTALL"
}

# ---------------------------------------------------------------- args ----
# Parsed by every subcommand: --key value pairs into ARG_<KEY> (dashes -> _).
parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            # flags that take no value; each name is a literal here, never input
            --backlog|--star|--add|--later|--patch) eval "ARG_${1#--}=1"; shift ;;
            --*)
                key=$(printf '%s' "${1#--}" | tr '-' '_')
                # the name becomes a variable name inside eval: anything else would run as code
                printf '%s' "$key" | grep -Eqx '[a-z][a-z0-9_]{0,40}' \
                    || die 4 "open-pr: invalid option: $(printf '%s' "$1" | LC_ALL=C tr -d '\000-\037\177' | cut -c1-60)"
                [ $# -ge 2 ] || die 1 "open-pr.sh: $1 needs a value"
                eval "ARG_${key}=\$2"
                shift 2 ;;
            *) die 1 "open-pr.sh: unexpected argument: $1" ;;
        esac
    done
}
arg() { eval "printf '%s' \"\${ARG_$1:-}\""; }
req() { v=$(arg "$1"); [ -n "$v" ] || die 1 "open-pr.sh: --$(printf '%s' "$1" | tr '_' '-') is required"; printf '%s' "$v"; }

# Validated identifier: owner/repo/branch/path fragments that enter commands.
check_ident() { printf '%s' "$2" | grep -Eq "$1" || die 4 "open-pr.sh: invalid value: $2"; }

# ------------------------------------------------------------- bitbucket ----
BB_API=""
BB_AUTH_KIND=""
bb_init() {
    o="$1"; r="$2"
    BB_API="https://api.bitbucket.org/2.0/repositories/$o/$r"
    umask 077
    if [ -n "${BITBUCKET_EMAIL:-}" ] && [ -n "${BITBUCKET_API_TOKEN:-}" ]; then
        printf 'user = "%s:%s"\n' "$BITBUCKET_EMAIL" "$BITBUCKET_API_TOKEN" > "$TMPD/bb.curlrc"
        BB_AUTH_KIND=user
    elif [ -n "${BITBUCKET_TOKEN:-}" ]; then
        printf 'header = "Authorization: Bearer %s"\n' "$BITBUCKET_TOKEN" > "$TMPD/bb.curlrc"
        BB_AUTH_KIND=bearer
    else
        die 6 "Bitbucket credentials missing. Set BITBUCKET_EMAIL + BITBUCKET_API_TOKEN (an Atlassian API token from account settings -> Security -> API tokens, app: Bitbucket, scopes read:pullrequest:bitbucket + write:pullrequest:bitbucket + read:account), or BITBUCKET_TOKEN (a repository/workspace access token). Put them in the env block of ~/.claude/settings.json. Never paste a token into chat."
    fi
}
# The credential travels via curl's own config file, never argv — argv is readable
# through `ps` by any user on the machine.
bb_curl() { curl -sS --fail-with-body --config "$TMPD/bb.curlrc" "$@"; }
# Walk every page of {values,next}. $1=url $2=jq program (run per page, raw out).
bb_paged() {
    next="$1"
    while [ -n "$next" ]; do
        page=$(bb_curl -D "$TMPD/bb.head" -L "$next") || { quota_note "$TMPD/bb.head"; err "paged: $page"; return 1; }
        quota_note "$TMPD/bb.head"; api_call
        printf '%s' "$page" | jq -r "$2" || return 1
        next=$(printf '%s' "$page" | jq -r '.next // empty')
    done
}
# One whole-diff fetch, cached per run: sizes and patch cut it at diff --git.
bb_diff_cached() {
    if [ ! -s "$TMPD/bb.diff" ]; then
        bb_curl -L "$BB_API/pullrequests/$1/diff" > "$TMPD/bb.diff"
    fi
    cat "$TMPD/bb.diff"
}

# ------------------------------------------------------------- gitlab ----
GL_PROJ=""
# --host goes to glab as GITLAB_HOST: unset, glab picks pwd's remote host or gitlab.com, and a
# self-hosted MR then answers 404 Project Not Found.
gl_init() {
    GL_PROJ="$1%2F$2"; need glab
    h=$(arg host)
    [ -z "$h" ] || { check_ident '^[A-Za-z0-9.-]+(:[0-9]+)?$' "$h"; export GITLAB_HOST="$h"; }
}
gl_mr_cached() {   # the base MR object, one fetch per run
    if [ ! -s "$TMPD/gl.mr" ]; then
        glab api "projects/$GL_PROJ/merge_requests/$1" > "$TMPD/gl.mr"
    fi
    cat "$TMPD/gl.mr"
}
gl_changes_cached() {
    if [ ! -s "$TMPD/gl.changes" ]; then
        glab api "projects/$GL_PROJ/merge_requests/$1/changes" > "$TMPD/gl.changes"
    fi
    cat "$TMPD/gl.changes"
}
gl_discussions_cached() {
    if [ ! -s "$TMPD/gl.disc" ]; then
        glab api --paginate "projects/$GL_PROJ/merge_requests/$1/discussions" > "$TMPD/gl.disc"
    fi
    cat "$TMPD/gl.disc"
}

# -------------------------------------------------------------- target ----
# A PR URL without its query, fragment, `/files` or `/changes` tab and trailing slash.
pr_url_strip() { printf '%s' "$1" | sed -E 's~[?#].*$~~; s~/(files|changes)/?$~~; s~/$~~'; }

# target <url> -> vendor/owner/repo/pull_number/host, or exit 4.
cmd_target() {
    url="${1:-}"; [ -n "$url" ] || die 4 "open-pr.sh target: no URL"
    stripped=$(pr_url_strip "$url")
    vendor=""; owner=""; repo=""; n=""
    if printf '%s' "$stripped" | grep -Eq '^https://github\.com/[^/]+/[^/]+/pull/[0-9]+$'; then
        vendor=github
        owner=$(printf '%s' "$stripped" | cut -d/ -f4); repo=$(printf '%s' "$stripped" | cut -d/ -f5)
        n=$(printf '%s' "$stripped" | cut -d/ -f7)
    elif printf '%s' "$stripped" | grep -Eq '^https://[^/]+/[^/]+/[^/]+/-/merge_requests/[0-9]+$'; then
        vendor=gitlab
        owner=$(printf '%s' "$stripped" | cut -d/ -f4); repo=$(printf '%s' "$stripped" | cut -d/ -f5)
        n=$(printf '%s' "$stripped" | cut -d/ -f8)
    elif printf '%s' "$stripped" | grep -Eq '^https://bitbucket\.org/[^/]+/[^/]+/pull-requests/[0-9]+$'; then
        vendor=bitbucket
        owner=$(printf '%s' "$stripped" | cut -d/ -f4); repo=$(printf '%s' "$stripped" | cut -d/ -f5)
        n=$(printf '%s' "$stripped" | cut -d/ -f7)
    else
        die 4 "open-pr.sh target: not a recognized PR/MR URL"
    fi
    check_ident '^[A-Za-z0-9_.-]+$' "$owner"; check_ident '^[A-Za-z0-9_.-]+$' "$repo"
    check_ident '^[0-9]+$' "$n"
    host=$(printf '%s' "$stripped" | cut -d/ -f3)
    printf 'vendor=%s\nowner=%s\nrepo=%s\npull_number=%s\nhost=%s\n' "$vendor" "$owner" "$repo" "$n" "$host"
}

# pr-ref <url> -> `<namespace>/<repo> !<n>` (GitLab) or `<namespace>/<repo> #<n>`, or exit 4.
# A label only, never an API target: unlike `target` it takes any host, GitLab subgroups
# (namespace `group/sub`), Bitbucket Server (namespace = project or user key) and any PR tab.
cmd_pr_ref() {
    url="${1:-}"; [ -n "$url" ] || die 4 "open-pr.sh pr-ref: no URL"
    ref=$(pr_url_strip "$url" | sed -nE \
        -e 's~^https?://[^/]+/(.+)/-/merge_requests/([0-9]+)(/.*)?$~\1 !\2~p' -e t \
        -e 's~^https?://[^/]+(/[^/]+)*/(projects|users)/([^/]+)/repos/([^/]+)/pull-requests/([0-9]+)(/.*)?$~\3/\4 #\5~p' -e t \
        -e 's~^https?://[^/]+/([^/]+/[^/]+)/pull(-requests)?/([0-9]+)(/.*)?$~\1 #\3~p')
    [ -n "$ref" ] || die 4 "open-pr.sh pr-ref: not a recognized PR/MR URL"
    check_ident '^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)+ [!#][0-9]+$' "$ref"
    printf '%s\n' "$ref"
}

# ------------------------------------------------------------- context ----
# Normalized sections, fixed order. Head SHA is fetched BEFORE the diff and the
# size list before the patch — the gate downstream depends on that order.
section() { printf '## %s\n' "$1"; }

ctx_info() {
    case "$V" in
        github) gh pr view "$URL" -R "$OWNER/$REPO" --json number,title,body,author,baseRefName,headRefName \
                  | jq '{number,title,body,author: .author.login,baseRefName,headRefName}' ;;
        gitlab) gl_mr_cached "$N" | jq '{number: .iid, title, body: .description, author: .author.username, baseRefName: .target_branch, headRefName: .source_branch}' ;;
        bitbucket) bb_curl "$BB_API/pullrequests/$N?fields=id,title,description,author.nickname,source.branch.name,destination.branch.name" \
                  | jq '{number: .id, title, body: .description, author: .author.nickname, baseRefName: .destination.branch.name, headRefName: .source.branch.name}' ;;
    esac
}
ctx_head() {
    case "$V" in
        github) gh pr view "$URL" -R "$OWNER/$REPO" --json headRefOid --jq .headRefOid ;;
        gitlab) gl_mr_cached "$N" | jq -r '.diff_refs.head_sha' ;;
        bitbucket) bb_curl "$BB_API/pullrequests/$N?fields=source.commit.hash" | jq -r '.source.commit.hash' ;;
    esac
}
ctx_files() {
    case "$V" in
        github) gh pr diff "$URL" -R "$OWNER/$REPO" --name-only ;;
        gitlab) gl_changes_cached "$N" | jq -r '.changes[] | if .old_path == .new_path then .new_path else (.old_path // empty), (.new_path // empty) end' | sort -u ;;
        bitbucket) bb_paged "$BB_API/pullrequests/$N/diffstat?pagelen=100&fields=next,values.old.path,values.new.path" \
                  '.values[] | if .old.path == .new.path then .new.path else (.old.path // empty), (.new.path // empty) end' ;;
    esac
}
ctx_sizes() {
    case "$V" in
        github) gh api --paginate "repos/$OWNER/$REPO/pulls/$N/files" --jq '.[] | if .patch == null then "UNKNOWN(no patch — too large/binary/rename) \(.filename)" else "\(.patch|length) \(.filename)" end' ;;
        gitlab) gl_changes_cached "$N" | jq -r '.changes[] | if (.collapsed // false) or (.too_large // false) then "UNKNOWN(collapsed or too large — no patch returned) \(.new_path)" else "\((.diff // "") | length) \(.new_path)" end' ;;
        bitbucket)
            # A binary file, or a diff Bitbucket declines to generate, has NO chunk at all —
            # reading that absence as 0 bytes would slip the largest file under every
            # threshold, so every diffstat path missing from the diff prints UNKNOWN.
            bb_diff_cached "$N" | LC_ALL=C awk '/^diff --git /{if(n)print s" "p; p=substr($0,index($0," b/")+3); s=0; n=1} n{s+=length($0)+1} END{if(n)print s" "p}' > "$TMPD/bb.sizes"
            cat "$TMPD/bb.sizes"
            ctx_files | while IFS= read -r f; do
                grep -qF " $f" "$TMPD/bb.sizes" || printf 'UNKNOWN(no diff chunk — binary or declined) %s\n' "$f"
            done ;;
    esac
}
ctx_diff() {
    m="$MAXPATCH"
    case "$V" in
        github) gh api --paginate "repos/$OWNER/$REPO/pulls/$N/files" --jq ".[] | select((.patch // \"\" | length) < $m) | \"diff --git a/\(.filename) b/\(.filename)\n\(.patch)\"" ;;
        gitlab) gl_changes_cached "$N" | jq -r --argjson m "$m" '.changes[] | select(((.diff // "") | length) < $m and (.diff // "") != "") | "diff --git a/\(.new_path) b/\(.new_path)\n\(.diff)"' ;;
        bitbucket) bb_diff_cached "$N" | LC_ALL=C awk -v m="$m" '/^diff --git /{if(n&&s<m)printf "%s",b; b=""; s=0; n=1} n{b=b $0 "\n"; s+=length($0)+1} END{if(n&&s<m)printf "%s",b}' ;;
    esac
}
ctx_commits() {
    case "$V" in
        github) gh pr view "$URL" -R "$OWNER/$REPO" --json commits --jq '.commits[].messageHeadline' ;;
        gitlab) glab api "projects/$GL_PROJ/merge_requests/$N/commits" | jq -r '.[].title' ;;
        bitbucket) bb_paged "$BB_API/pullrequests/$N/commits?pagelen=100&fields=next,values.message" '.values[].message | split("\n")[0]' ;;
    esac
}
# One line of JSON per diff comment, the same shape on every vendor:
# {id, body, user, path, line, side, in_reply_to}; line and side null = a comment on the whole file.
ctx_comments() {
    case "$V" in
        github) gh api --paginate "repos/$OWNER/$REPO/pulls/$N/comments" \
                  | jq -c '.[] | (.line // .original_line) as $l | {id, body, user: .user.login, path, line: $l, side: (if $l then .side // "RIGHT" else null end), in_reply_to: (.in_reply_to_id // null)}' ;;
        gitlab) gl_discussions_cached "$N" | jq -c '.[] | .notes as $ns | $ns[0].id as $root | $ns[] | select(.position != null) | {id, body, user: .author.username, path: (.position.new_path // .position.old_path), line: (.position.new_line // .position.old_line), side: (if .position.new_line then "RIGHT" elif .position.old_line then "LEFT" else null end), in_reply_to: (if .id == $root then null else $root end)}' ;;
        bitbucket) bb_paged "$BB_API/pullrequests/$N/comments?pagelen=100&fields=next,values.id,values.content.raw,values.user.nickname,values.inline,values.parent.id,values.deleted" \
                  '.values[] | select(.deleted != true and .inline != null) | {id, body: .content.raw, user: .user.nickname, path: .inline.path, line: (.inline.to // .inline.from), side: (if .inline.to then "RIGHT" elif .inline.from then "LEFT" else null end), in_reply_to: (.parent.id // null)} | @json' ;;
    esac
}
ctx_ci() {
    case "$V" in
        github) gh pr checks "$URL" -R "$OWNER/$REPO" --json bucket,name,link --jq '.[] | "\(.bucket) \(.name) — \(.link)"' || true ;;
        gitlab) glab api "projects/$GL_PROJ/merge_requests/$N/pipelines" | jq -r '.[] | "\(if .status == "failed" or .status == "canceled" then "fail" elif .status == "success" then "pass" else "pending" end) pipeline #\(.id) — \(.web_url)"' || true ;;
        bitbucket) bb_paged "$BB_API/pullrequests/$N/statuses?pagelen=100&fields=next,values.state,values.name,values.url" \
                  '.values[] | "\(if .state == "SUCCESSFUL" then "pass" elif .state == "FAILED" or .state == "STOPPED" then "fail" else "pending" end) \(.name) — \(.url)"' || true ;;
    esac
}
# FILE-level findings live in a review object on GitHub; on GitLab/Bitbucket the
# overview is a TOP-LEVEL note/comment — returned here in the same row shape, or
# fix.md could never see a FILE finding on those vendors.
ctx_reviews() {
    case "$V" in
        github) gh api --paginate "repos/$OWNER/$REPO/pulls/$N/reviews" | jq -c '.[] | {id, body, user: .user.login, state}' ;;
        gitlab) gl_discussions_cached "$N" | jq -c '.[] | .notes[0] | select(.position == null and .system != true) | {id, body, user: .author.username, state: "COMMENTED"}' ;;
        bitbucket) bb_paged "$BB_API/pullrequests/$N/comments?pagelen=100&fields=next,values.id,values.content.raw,values.user.nickname,values.inline,values.parent.id,values.deleted" \
                  '.values[] | select(.deleted != true and .inline == null and .parent == null) | {id, body: .content.raw, user: .user.nickname, state: "COMMENTED"} | @json' ;;
    esac
}
ctx_account() {
    case "$V" in
        github) gh api user --jq .login ;;
        gitlab) glab api user | jq -r .username ;;
        bitbucket) if [ "$BB_AUTH_KIND" = bearer ]; then printf 'UNKNOWN\n'; else bb_curl "https://api.bitbucket.org/2.0/user?fields=nickname" | jq -r .nickname; fi ;;
    esac
}
# {thread_id, resolved, comment_ids:[...]} per thread, same shape everywhere.
ctx_threads() {
    case "$V" in
        github) gh api graphql -f query='query($o:String!,$r:String!,$n:Int!){repository(owner:$o,name:$r){pullRequest(number:$n){reviewThreads(first:100){nodes{id isResolved comments(first:100){nodes{databaseId}}}}}}}' \
                  -f o="$OWNER" -f r="$REPO" -F n="$N" \
                  | jq -c '.data.repository.pullRequest.reviewThreads.nodes[] | {thread_id: .id, resolved: .isResolved, comment_ids: [.comments.nodes[].databaseId]}' ;;
        gitlab) gl_discussions_cached "$N" | jq -c '.[] | {thread_id: .id, resolved: (.resolved // false), comment_ids: [.notes[].id]}' ;;
        bitbucket) bb_paged "$BB_API/pullrequests/$N/comments?pagelen=100&fields=next,values.id,values.parent.id,values.resolution,values.deleted" \
                  '.values[] | select(.deleted != true) | {id, parent: (.parent.id // null), resolved: (.resolution != null)} | @json' \
                  | jq -c -s '. as $all | $all[] | select(.parent == null) as $r | {thread_id: $r.id, resolved: $r.resolved, comment_ids: ([$r.id] + [$all[] | select(.parent == $r.id) | .id])}' ;;
    esac
}

cmd_context() {
    parse_args "$@"
    V=$(req vendor); OWNER=$(req owner); REPO=$(req repo); N=$(req pr)
    HOST=$(arg host); MAXPATCH=$(arg max_patch_bytes)
    check_ident '^[A-Za-z0-9_.-]+$' "$OWNER"; check_ident '^[A-Za-z0-9_.-]+$' "$REPO"; check_ident '^[0-9]+$' "$N"
    sections=$(arg sections); [ -n "$sections" ] || sections="info,head,files,sizes,diff,commits,comments,ci"
    case "$V" in
        github) need gh; URL="https://${HOST:-github.com}/$OWNER/$REPO/pull/$N" ;;
        gitlab) gl_init "$OWNER" "$REPO" ;;
        bitbucket) bb_init "$OWNER" "$REPO" ;;
        *) die 1 "open-pr.sh: unknown vendor: $V" ;;
    esac
    case ",$sections," in *,diff,*) [ -n "$MAXPATCH" ] || die 1 "open-pr.sh context: --max-patch-bytes is required with the diff section";; esac
    # Fixed order regardless of the order given: head before diff, sizes before patch.
    for s in info head files sizes diff commits comments ci reviews account threads; do
        case ",$sections," in *,"$s",*) ;; *) continue ;; esac
        case "$s" in
            info)     section "PR info";           ctx_info ;;
            head)     section "Head SHA";          ctx_head ;;
            files)    section "Files";             ctx_files ;;
            sizes)    section "Diff size per file"; ctx_sizes ;;
            diff)     section "Diff";              ctx_diff ;;
            commits)  section "Commits";           ctx_commits ;;
            comments) section "Old comments";      ctx_comments ;;
            ci)       section "CI checks";         ctx_ci ;;
            reviews)  section "Reviews";           ctx_reviews ;;
            account)  section "Account";           ctx_account ;;
            threads)  section "Review threads";    ctx_threads ;;
        esac
    done
}

# -------------------------------------------------------------- remotes ----
# The one reading of a git remote URL — repo-target, locate-repo and find_remote all use it:
# http(s)://[user@]host[:port]/o/r · ssh|git+ssh|ssh+git|git://[user@]host[:port]/o/r · [user@]host:o/r (scp form).
# Prints `<host> <path>`: an http(s) port stays on the host (the web host the API answers on), an
# ssh one is dropped (another service on the same machine); path loses its outer slashes and .git.
# Exit 2: another scheme; exit 1: no host at all, i.e. a local path.
url_host_path() {
    case "$1" in
        https://*|http://*) hp=${1#*://}; auth=${hp%%/*}; path=${hp#*/}; host=${auth##*@} ;;
        ssh://*|git+ssh://*|ssh+git://*|git://*) hp=${1#*://}; auth=${hp%%/*}; path=${hp#*/}; host=${auth##*@}; host=${host%%:*} ;;
        *://*) return 2 ;;
        /*|.*|*\\*) return 1 ;;
        *:*) auth=${1%%:*}; path=${1#*:}; host=${auth##*@} ;;
        *) return 1 ;;
    esac
    [ -n "$host" ] || return 1
    printf '%s %s\n' "$host" "$(printf '%s' "$path" | sed -E 's~^/+~~; s~/+$~~; s~\.git$~~')"
}

# remote_matches <url> <host> <owner/repo>: the URL reaches that repository on that host. An
# http(s) remote names the web instance, so its host:port must equal --host (an https :443 or an
# http :80 counts as unwritten); an ssh or git one names a service port of its own, so hostnames
# compare without a port. Two more forms count: a local mirror path ending /<host>/<owner>/<repo>
# (<host> with --host's port, if any), and an ssh host
# alias (git@github-work:o/r, one per account) whose `ssh -G` HostName — read for the URL's own
# user, from the user's ssh config, nothing contacted — is the host.
remote_matches() {
    want=$(printf '%s' "$2" | tr 'A-Z' 'a-z' | sed -E 's~:443$~~'); want_h=${want%%:*}
    want_p=$(printf '%s' "$3" | tr 'A-Z' 'a-z')
    u=$(printf '%s' "$1" | tr 'A-Z' 'a-z')
    rc=0; hp=$(url_host_path "$u") || rc=$?
    # another scheme (ftps://, rsync://…) is no local path: the mirror suffix below never applies
    [ "$rc" -ne 2 ] || return 1
    if [ "$rc" -eq 0 ]; then
        h=${hp%% *}
        [ "${hp#* }" = "$want_p" ] || return 1
        case "$u" in
            https://*) [ "$(printf '%s' "$h" | sed -E 's~:443$~~')" = "$want" ]; return ;;
            http://*) [ "$(printf '%s' "$h" | sed -E 's~:80$~~')" = "$want" ]; return ;;
        esac
        h=${h%%:*}
        [ "$h" != "$want_h" ] || return 0
        case "$u" in git://*) return 1 ;; esac
        # a bare name only: the remote of a submodule comes from the PR's own .gitmodules
        printf '%s' "$h" | grep -Eqx '[a-z0-9][a-z0-9._-]*' || return 1
        command -v ssh >/dev/null 2>&1 || return 1
        a=${1#*://}; a=${a%%[:/]*}; usr=""
        case "$a" in *@*) usr=${a%%@*} ;; esac
        printf '%s' "$usr" | grep -Eqx '([A-Za-z0-9_][A-Za-z0-9._-]*)?' || return 1
        [ "$(ssh -G ${usr:+-l "$usr"} "$h" 2>/dev/null | sed -n 's/^hostname //p' | tr 'A-Z' 'a-z')" = "$want_h" ]
        return
    fi
    case "$(printf '%s' "$u" | sed -E 's~/+$~~; s~\.git$~~')" in */"$want/$want_p") return 0 ;; esac
    return 1
}

# remotes_matching <dir> <host> <owner/repo> [push]: the name of each remote of <dir> that
# remote_matches, 1 per line, read from the effective URL (insteadOf applied) — the fetch URL, or
# with `push` EVERY push URL, since `git push` sends to each one.
remotes_matching() {
    for rn in $(git -C "$1" remote 2>/dev/null); do
        urls=$(git -C "$1" remote get-url ${4:+--push --all} "$rn" 2>/dev/null | grep .) || continue
        printf '%s\n' "$urls" | { while IFS= read -r ru; do remote_matches "$ru" "$2" "$3" || exit 1; done; } \
            && printf '%s\n' "$rn"
    done
}

# ---------------------------------------------------------- locate-repo ----
# pwd itself, else every git checkout up to 4 levels below it — a workspace holds child repos (or
# submodules) named anything, often on another vendor than its own remote.
cmd_locate_repo() {
    parse_args "$@"
    OWNER=$(req owner); REPO=$(req repo); HOST=$(req host)
    if [ -n "$(remotes_matching . "$HOST" "$OWNER/$REPO")" ]; then printf '.\n'; return 0; fi
    # one path per line, read whole: a checkout directory may hold spaces
    found=$(find . -mindepth 2 -maxdepth 5 -name .git 2>/dev/null | grep -Ev '/(node_modules|notebooks/review|worktrees)/' \
        | while IFS= read -r g; do
            d=${g%/.git}
            if [ -n "$(remotes_matching "$d" "$HOST" "$OWNER/$REPO")" ]; then printf '%s\n' "$d"; fi
        done)
    count=$(printf '%s' "$found" | grep -c . || true)
    case "$count" in
        1) printf '%s\n' "$found" ;;
        0) die 5 "no directory here has a git remote matching $HOST $OWNER/$REPO" ;;
        *) err "multiple candidates:"; printf '%s\n' "$found" >&2; exit 5 ;;
    esac
}

# ----------------------------------------------------------- list-repos ----
# A remote repo-target cannot read is skipped.
cmd_list_repos() {
    parse_args "$@"
    D=$(arg dir); [ -n "$D" ] || D=.
    [ -d "$D" ] || die 5 "open-pr.sh list-repos: no such directory: $D"
    D=$(cd "$D" && pwd)
    # Skipped below D only: D itself may sit in a worktrees/ directory (a git worktree, whose .git
    # is a file — found too).
    find "$D" -maxdepth 4 -name .git 2>/dev/null | sort \
        | while IFS= read -r g; do
            case "/${g#"$D"/}" in */node_modules/*|*/notebooks/review/*|*/worktrees/*) continue ;; esac
            d=${g%/.git}
            last=$(git -C "$d" log -1 --format=%cI 2>/dev/null || true)
            for r in $(git -C "$d" remote 2>/dev/null); do
                rt=$( (cmd_repo_target --repo-dir "$d" --remote "$r") 2>/dev/null) || continue
                printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$d" "$r" \
                    "$(printf '%s\n' "$rt" | sed -n 's/^vendor=//p')" "$(printf '%s\n' "$rt" | sed -n 's/^owner=//p')" \
                    "$(printf '%s\n' "$rt" | sed -n 's/^repo=//p')" "$(printf '%s\n' "$rt" | sed -n 's/^host=//p')" "$last"
            done
        done
}

# ---------------------------------------------------------- repo-target ----
# Same lines as target, minus pull_number.
cmd_repo_target() {
    parse_args "$@"
    D=$(req repo_dir); RM=$(arg remote)
    if [ -n "$RM" ]; then
        check_ident '^[A-Za-z0-9_.-]+$' "$RM"
        url=$(git -C "$D" remote get-url "$RM" 2>/dev/null) \
            || die 5 "open-pr.sh repo-target: $D has no remote named $RM"
    else
        url=$(git -C "$D" remote get-url origin 2>/dev/null) || {
            rs=$(git -C "$D" remote 2>/dev/null) || rs=""
            [ -n "$rs" ] && [ "$(printf '%s\n' "$rs" | grep -c .)" = 1 ] \
                || die 5 "open-pr.sh repo-target: $D has no origin remote and not exactly one other"
            url=$(git -C "$D" remote get-url "$rs")
        }
    fi
    hp=$(url_host_path "$url") || case $? in
        2) die 5 "open-pr.sh repo-target: unsupported remote URL scheme: $url" ;;
        *) die 5 "open-pr.sh repo-target: the remote is not a hosted URL: $url" ;;
    esac
    host=${hp%% *}; path=${hp#* }
    # owner/repo exactly — the only shape target and every other subcommand take
    printf '%s' "$path" | grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' \
        || die 5 "open-pr.sh repo-target: remote path is not owner/repo: $path"
    printf '%s' "$host" | grep -Eq '^[A-Za-z0-9.-]+(:[0-9]+)?$' \
        || die 5 "open-pr.sh repo-target: invalid remote host: $host"
    case "$(printf '%s' "$host" | tr 'A-Z' 'a-z')" in
        github.com) vendor=github ;;
        bitbucket.org) vendor=bitbucket ;;
        *) vendor=gitlab ;;
    esac
    printf 'vendor=%s\nowner=%s\nrepo=%s\nhost=%s\n' "$vendor" "${path%%/*}" "${path#*/}" "$host"
}

# ------------------------------------------------------------ checkout ----
# The remote whose URL matches the PR's host + owner/repo (remote_matches). A clone can carry one
# remote per vendor — a blind `origin` fetches or pushes the wrong host there — so no match is an
# error (exit 5), never a guess.
find_remote() {   # $1 = git dir, $2 = host, $3 = owner/repo, $4 = push: match the push URL
    m=$(remotes_matching "$1" "$2" "$3" "${4:-}" | head -n 1)
    [ -n "$m" ] || die 5 "open-pr.sh: no git remote of $1 points at $2 $3. Add that remote (git remote add <name> <url>), or pass the --host its URL names."
    printf '%s' "$m"
}

# Vendor checkout into an existing directory (worktree or submodule checkout).
vendor_checkout() {   # $1 = directory
    d="$1"
    case "$V" in
        github)
            git -C "$d" fetch "$REMOTE" "refs/pull/$N/head" && git -C "$d" checkout --detach FETCH_HEAD ;;
        gitlab)
            git -C "$d" fetch "$REMOTE" "refs/merge-requests/$N/head:refs/remotes/$REMOTE/merge-requests/$N" \
                && git -C "$d" checkout --detach "refs/remotes/$REMOTE/merge-requests/$N" ;;
        bitbucket)
            src=$(bb_curl "$BB_API/pullrequests/$N?fields=source.repository.full_name,source.branch.name,source.commit.hash")
            s_repo=$(printf '%s' "$src" | jq -r '.source.repository.full_name')
            s_branch=$(printf '%s' "$src" | jq -r '.source.branch.name')
            s_commit=$(printf '%s' "$src" | jq -r '.source.commit.hash')
            if [ "$(printf '%s' "$s_repo" | tr 'A-Z' 'a-z')" = "$(printf '%s/%s' "$OWNER" "$REPO" | tr 'A-Z' 'a-z')" ]; then
                git -C "$d" fetch "$REMOTE" "$s_branch"
            else
                git -C "$d" fetch "https://bitbucket.org/$s_repo.git" "$s_branch"
            fi
            git -C "$d" checkout --detach "$s_commit" \
                || die 3 "the source branch was force-pushed since the PR data was read — $s_commit is unreachable. Call the run again." ;;
    esac
}

# Checkouts of one repo share its .git: two at once race on fetch ref locks and the worktree
# list. The lock holds the owner's pid so one left by a killed run is reclaimed.
LOCK_DIR=""
repo_lock() {   # $1 = any directory inside the repo
    common=$(git -C "$1" rev-parse --git-common-dir) || die 1 "open-pr.sh checkout: $1 is not a git repository"
    case "$common" in /*|[A-Za-z]:[\\/]*) ;; *) common="$(cd "$1" && pwd)/$common" ;; esac
    lock="$common/open-pr-checkout.lock"
    wait_max=$(arg lock_timeout); [ -n "$wait_max" ] || wait_max=120
    check_ident '^[0-9]+$' "$wait_max"
    dir_lock "$lock" "$wait_max" \
        "open-pr.sh checkout: another checkout of this repo still holds $lock after ${wait_max}s. If no review is running, delete that directory and call the run again."
}
# claim <dir>: take <dir> as a lock — mkdir, then its `pid` file created with noclobber (the shell's
# own O_EXCL open) holding this shell's pid. The pid file decides: uutils mkdir (Ubuntu 26.04's)
# can report success to two concurrent callers of one path, so a caller whose mkdir "won" but whose
# pid file lost holds nothing. Same in open-pr-watch.sh.
claim() { mkdir "$1" 2>/dev/null && ( set -C; printf '%s\n' "$$" > "$1/pid" ) 2>/dev/null; }
# dir_lock <lock dir> <seconds to wait> <message on timeout>: claim, the same protocol as
# open-pr-watch.sh's lock(), so either script waits on the other. A lock whose holder
# is dead, or that has no pid after 5 s (a holder killed between its mkdir and its pid write), is
# removed under a second lock, <lock dir>.reclaim, once its pid reads the same there: a waiter
# that saw the old lock never removes the new one another waiter took meanwhile. A .reclaim
# older than 5 s belongs to a reclaimer that died; it is removed. The 5 s: LOCK_RECLAIM, which
# only the test suite shortens (OPEN_PR_TEST_LOCK_RECLAIM).
LOCK_RECLAIM=${OPEN_PR_TEST_LOCK_RECLAIM:-5}
dir_lock() {
    waited=0; nopid=0; stuck=0
    until claim "$1"; do
        owner=$(cat "$1/pid" 2>/dev/null || true)
        if { [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; } || { [ -z "$owner" ] && [ "$nopid" -ge "$LOCK_RECLAIM" ]; }; then
            if claim "$1.reclaim"; then
                [ "$(cat "$1/pid" 2>/dev/null || true)" != "$owner" ] || rm -rf "$1"
                rm -rf "$1.reclaim"; nopid=0; stuck=0; continue
            fi
            stuck=$((stuck + 1)); [ "$stuck" -lt "$LOCK_RECLAIM" ] || { rm -rf "$1.reclaim"; stuck=0; }
        fi
        [ -n "$owner" ] || nopid=$((nopid + 1))
        [ "$waited" -lt "$2" ] || die 1 "$3"
        sleep 1; waited=$((waited + 1))
    done
    LOCK_DIR="$1"
}
repo_unlock() { [ -z "$LOCK_DIR" ] || rm -rf "$LOCK_DIR"; LOCK_DIR=""; }

cmd_checkout() {
    parse_args "$@"
    V=$(req vendor); OWNER=$(req owner); REPO=$(req repo); N=$(req pr)
    HEAD_SHA=$(req head_sha); BASE=$(req base)
    check_ident '^[A-Za-z0-9_.-]+$' "$OWNER"; check_ident '^[A-Za-z0-9_.-]+$' "$REPO"; check_ident '^[0-9]+$' "$N"
    check_ident '^[0-9a-fA-F]+$' "$HEAD_SHA"
    case "$V" in github) need gh ;; gitlab) : ;; bitbucket) bb_init "$OWNER" "$REPO" ;; esac

    HOST=$(arg host)
    if [ -z "$HOST" ]; then
        case "$V" in github) HOST=github.com ;; gitlab) HOST=gitlab.com ;; bitbucket) HOST=bitbucket.org ;; esac
    fi
    sub=$(arg submodule_path)
    if [ -n "$sub" ]; then
        # Submodule variant: init the bumped path, check the submodule PR out
        # into it, gate it, and fetch ITS base ref. Runs inside --worktree.
        W=$(req worktree)
        repo_lock "$W"
        git -C "$W" submodule update --init -- "$sub" >&2
        target="$W/$sub"
        REMOTE=$(find_remote "$target" "$HOST" "$OWNER/$REPO")
    else
        repo_dir=$(req repo_dir)
        data=$(data_dir "$repo_dir")
        target="$data/$REPO/worktrees/pr$N-$$$(awk 'BEGIN{srand();printf "%d", rand()*32768}')"
        # before the worktree exists: a repo with no remote for this PR leaves nothing behind
        REMOTE=$(find_remote "$repo_dir" "$HOST" "$OWNER/$REPO")
        repo_lock "$repo_dir"
        git -C "$repo_dir" worktree add "$target" --detach >&2
    fi

    # The head SHA is content-addressed: already present locally (any earlier
    # fetch) ⇒ detach straight to it — the checkout must not depend on a
    # git-network credential the API path never needed.
    if git -C "$target" rev-parse --verify --quiet "$HEAD_SHA^{commit}" >/dev/null 2>&1; then
        git -C "$target" checkout --detach "$HEAD_SHA" >&2
    else
        vendor_checkout "$target" >&2 || true
    fi
    # Head-SHA gate: the tree on disk must be the commit the diff was read at.
    # One retry re-runs the checkout (a ref that had not caught up resolves on
    # the second fetch; an errored checkout stays put). A third attempt would
    # only hide the mismatch, so there is none.
    gate_ok=""
    for attempt in 1 2; do
        have=$(git -C "$target" rev-parse HEAD 2>/dev/null || printf 'NONE')
        case "$have" in "$HEAD_SHA"*) gate_ok=1; break ;; esac
        [ "$attempt" = 1 ] && vendor_checkout "$target" >&2 || true
    done
    if [ -z "$gate_ok" ]; then
        err "head-SHA gate failed: worktree HEAD $have does not match the PR head $HEAD_SHA."
        err "tree left at: $target"
        exit 2
    fi
    # The explicit refspec is what creates origin/<base> — a single-branch or
    # shallow clone otherwise lands FETCH_HEAD alone and merge-base dies later.
    # A failure (e.g. an SSH remote with no key) must not kill the gated tree,
    # but it may not stay silent either: LEFT confirmation degrades without it.
    git -C "$target" fetch "$REMOTE" "+$BASE:refs/remotes/origin/$BASE" >&2 \
        || err "warning: could not fetch $REMOTE/$BASE — LEFT line confirmation will be UNCONFIRMABLE"
    repo_unlock
    printf 'worktree=%s\nhead=%s\n' "$target" "$(git -C "$target" rev-parse HEAD)"
}

# ---------------------------------------------------------- verify-line ----
# Prints the real content of the target line so the caller can judge the match.
# LEFT reads the merge base — never the base tip, a different blob once the
# base branch moved — and an empty merge-base result is caught before git show
# would silently read the index.
cmd_verify_line() {
    parse_args "$@"
    W=$(req worktree); P=$(req path); L=$(req line); SIDE=$(req side); BASE=$(req base)
    check_ident '^[0-9]+$' "$L"
    case "$SIDE" in
        RIGHT)
            [ -f "$W/$P" ] || { printf 'UNCONFIRMABLE no such file in the worktree\n'; return 0; }
            total=$(grep -c '' < "$W/$P") || total=0
            out=$(sed -n "${L}p" "$W/$P") ;;
        LEFT)
            mb=$(git -C "$W" merge-base "origin/$BASE" HEAD 2>/dev/null || true)
            if [ -z "$mb" ]; then printf 'UNCONFIRMABLE no merge base (shallow clone or unresolvable origin/%s)\n' "$BASE"; return 0; fi
            blob=$(git -C "$W" show "$mb:$P" 2>/dev/null) \
                || { printf 'UNCONFIRMABLE path not in the merge-base tree\n'; return 0; }
            total=$(printf '%s\n' "$blob" | grep -c '')
            out=$(printf '%s\n' "$blob" | sed -n "${L}p") ;;
        *) die 1 "open-pr.sh verify-line: --side must be LEFT or RIGHT" ;;
    esac
    # Judged by the real line count — an empty result alone cannot distinguish a
    # blank line inside the file (a valid anchor) from a line past EOF.
    [ "$L" -le "$total" ] || { printf 'UNCONFIRMABLE line %s is past the end of the file (%s lines)\n' "$L" "$total"; return 0; }
    printf '%s\n' "$out"
}

# ---------------------------------------------------------------- post ----
# One payload shape on every vendor:
#   {"body": "<overview>", "commit_id": "<sha>",
#    "comments": [{"path","line","side","body"}, ...]}
# post   -> create the vendor's unpublished stage (GitHub: pending review;
#           GitLab: draft notes; Bitbucket has none — the payload file IS the
#           unpublished stage, nothing reaches the PR).
# publish-> make it visible (GitHub: event=COMMENT; GitLab: bulk_publish;
#           Bitbucket: one POST per part, overview first).
# verify -> report what the PR actually shows.
# vendor_init: the repo-level half (vendor, owner, repo, credentials); post_init adds the PR.
vendor_init() {
    V=$(req vendor); OWNER=$(req owner); REPO=$(req repo)
    check_ident '^[A-Za-z0-9_.-]+$' "$OWNER"; check_ident '^[A-Za-z0-9_.-]+$' "$REPO"
    case "$V" in
        github) need gh ;; gitlab) gl_init "$OWNER" "$REPO" ;; bitbucket) bb_init "$OWNER" "$REPO" ;;
        *) die 1 "open-pr.sh: unknown vendor: $V" ;;
    esac
}
post_init() { vendor_init; N=$(req pr); check_ident '^[0-9]+$' "$N"; }
post_error_hint() {
    case "$V" in
        github) err "hint: 422 = a comments[] entry off the diff (the PR changed since post read its files). commit_id rejected = force-pushed since the diff was read — no payload fix exists, the run must be called again." ;;
        gitlab) err "hint: a rejected draft note is usually a bad position (wrong sha triple, or the diff changed since post read it)." ;;
        bitbucket) err "hint: a 400 naming inline is a bad anchor — the diff changed since publish read it. Re-post only the parts verify shows missing; a duplicate has no bulk undo." ;;
    esac
}
# The suffix post/publish append to the overview body: a blank line, then the review marker.
review_stamp() { printf '\n\n%s' "$(marker_text review)"; }
# The caller's own unpublished review on PR N as `{id, commit, ours}`, or nothing. A pending GitHub
# review and a GitLab draft note are listed to their author alone: whatever is listed is the
# caller's. ours = this plugin wrote it — GitHub: the overview; GitLab: every note, an overview or a
# finding (a post that failed part-way leaves findings alone). Bitbucket: post stages nothing on the PR.
pending_draft() {
    case "$V" in
        github)
            gh api --paginate "repos/$OWNER/$REPO/pulls/$N/reviews?per_page=100" \
                | jq -c -s "$JQ_MARKED$JQ_OVERVIEW"'[.[] | .[]? | objects | select(.state == "PENDING")][0] // empty
                    | {id: (.id | tostring), commit: (.commit_id // "UNKNOWN"), ours: ((.body // "") | our_overview)}
                    | .overview = .ours' ;;
        gitlab)
            glab api --paginate "projects/$GL_PROJ/merge_requests/$N/draft_notes?per_page=100" \
                | jq -c -s "$JQ_MARKED$JQ_OVERVIEW"'[.[] | .[]? | objects] | select(length > 0)
                    | {id: (map(.id | tostring) | join(",")),
                       commit: ([.[] | .commit_id // .position.head_sha // empty][0] // "UNKNOWN"),
                       ours: all(.[]; (.note // "") | our_overview or marked("finding")),
                       overview: any(.[]; (.note // "") | our_overview)}' ;;
        bitbucket) ;;
    esac
}
# pr_changes: every file of the PR as [{old_path, new_path, diff}]; diff = its hunks, "" when the
# vendor sent none (too large, binary, collapsed) — the file is still in the PR.
pr_changes() {
    case "$V" in
        github) gh api --paginate "repos/$OWNER/$REPO/pulls/$N/files?per_page=100" \
                  | jq -s '[.[][] | {old_path: (.previous_filename // .filename), new_path: .filename, diff: (.patch // "")}]' ;;
        gitlab) gl_changes_cached "$N" | jq '[.changes[] | {old_path, new_path, diff: (.diff // "")}]' ;;
        bitbucket)
            # the whole diff cut at `diff --git a/O b/N`; a diffstat path with no chunk joins with no hunks
            ctx_files > "$TMPD/bb.files"
            bb_diff_cached "$N" | jq -Rs --rawfile f "$TMPD/bb.files" '
                [("\n" + .) | split("\ndiff --git ")[1:][] | split("\n") as $ls
                 | ($ls[0] | capture("^a/(?<o>.*) b/(?<n>.*)$")) | {old_path: .o, new_path: .n, diff: ($ls[1:] | join("\n"))}] as $c
                | $c + [$f | split("\n")[] | select(. != "") | select(. as $p | $c | any(.old_path == $p or .new_path == $p) | not)
                        | {old_path: ., new_path: ., diff: ""}]' ;;
    esac
}
# place($changes): where a payload comment {path, line, side, body} lands, one rule on every vendor:
#   {kind: "line"} + old_path, new_path, and the line as the diff numbers it — an added line new_line,
#     a removed one old_line, an unchanged one inside a hunk BOTH (GitLab: new_line alone there drafts
#     fine but fails the publish with a 500);
#   {kind: "file"} + old_path, new_path: the file is in the PR, the line in none of its hunks;
#   {kind: "overview"}: the file is not in the PR.
# anchored: the body of a comment off its line, opening with the `path:line` it was about, a paragraph
# of its own (a single newline would join it to the finding's first line).
JQ_PLACE='def place($changes): . as $c
    | first($changes[] | select(.new_path == $c.path or .old_path == $c.path)) // null
    | if . == null then {kind: "overview"} else
        {old_path, new_path} + (reduce (.diff | split("\n")[]) as $l ({o: 0, n: 0, in: false, hit: null};
            if .hit then .
            elif ($l | startswith("@@")) then
                ([$l | capture("^@@ -(?<o>[0-9]+)(,[0-9]+)? \\+(?<n>[0-9]+)(,[0-9]+)? @@")][0]) as $h
                | if $h then .o = ($h.o | tonumber) | .n = ($h.n | tonumber) | .in = true else .in = false end
            elif .in | not then .
            elif ($l | startswith(" ")) then
                (if ($c.side == "RIGHT" and .n == $c.line) or ($c.side == "LEFT" and .o == $c.line)
                 then .hit = {old_line: .o, new_line: .n} else . end) | .o += 1 | .n += 1
            elif ($l | startswith("+")) then
                (if $c.side == "RIGHT" and .n == $c.line then .hit = {new_line: .n} else . end) | .n += 1
            elif ($l | startswith("-")) then
                (if $c.side == "LEFT" and .o == $c.line then .hit = {old_line: .o} else . end) | .o += 1
            else . end)
          | .hit | if . then {kind: "line"} + . else {kind: "file"} end)
      end;
    def anchored: "`\(.path):\(.line)`\n\n\(.body)";'
# gl_position($type; $refs): a GitLab draft/discussion position for placed comment `.`, $type "text" or "file".
# bb_inline: a Bitbucket inline anchor on the line of placed comment `.` (RIGHT = to, LEFT = from).
JQ_ANCHOR='def gl_position($type; $refs): {position_type: $type, base_sha: $refs.base_sha, start_sha: $refs.start_sha,
        head_sha: $refs.head_sha} + (.p | del(.kind));
    def bb_inline: {path: .p.new_path} + (if .c.side == "RIGHT" then {to: .c.line} else {from: .c.line} end);'
# with_moved($m): the overview body with each finding in $m under its severity heading — the heading
# added in severity order when missing, before any other `#### ` heading (the skipped-files list); a
# finding without a severity goes last.
JQ_WITH_MOVED='def ov_sev: ["🔴", "🟠", "🔵", "📝"];
    def ov_rank: sub("^####\\s*"; "") as $t | first(range(4) as $i | select($t | startswith(ov_sev[$i])) | $i) // 4;
    def ov_put($at; $add): (.[:$at] | until(length == 0 or .[-1] != ""; .[:-1])) + [""] + $add
        + (if $at < length then [""] + .[$at:] else [] end);
    def with_moved($m): if $m == [] then . else
        reduce range(5) as $r (split("\n"); . as $L
            | [$m[] | ([.body | sev_of][0] // "") as $s | select((ov_sev | index($s) // 4) == $r) | anchored] as $its
            | if $its == [] then .
              else ($its | join("\n\n") | split("\n")) as $add
                | (first(range(length) | select($r < 4 and ($L[.] | startswith("#### ") and ov_rank == $r))) // null) as $h
                | if $h != null then ov_put(first(range($h + 1; length) | select($L[.] | test("^#{1,4} "))) // length; $add)
                  elif $r == 4 then ov_put(length; $add)
                  else ov_put(first(range(length) | select($L[.] | startswith("#### ") and ov_rank > $r)) // length;
                              ["#### " + (["🔴 MUST FIX", "🟠 SHOULD FIX", "🔵 SUGGESTION", "📝 NOTE"] | .[$r]), ""] + $add) end end)
        | join("\n") end;'
# place_all: each payload comment {i, c, p}: its index, itself, its placement — one per line in
# $TMPD/placed. A file comment the vendor refuses is appended to $TMPD/refused with kind "overview".
place_all() {
    pr_changes > "$TMPD/changes.json" || { err "open-pr.sh: could not read the PR's files to place its comments"; exit 1; }
    jq -c --slurpfile ch "$TMPD/changes.json" "$JQ_PLACE"'.comments | to_entries[] | {i: .key, c: .value, p: (.value | place($ch[0]))}' \
        "$F" > "$TMPD/placed"
    : > "$TMPD/refused"
}
refuse() { printf '%s\n' "$1" | jq -c '.p = {kind: "overview"}' >> "$TMPD/refused"; }
placed_now() { cat "$TMPD/placed" "$TMPD/refused" | jq -c -s 'group_by(.i) | map(last) | .[]'; }
# One line per comment `post` could not anchor on its line: `moved_to_file=` / `moved_to_overview=` `path:line`.
moves() { placed_now | jq -r 'select(.p.kind != "line") | "moved_to_\(.p.kind)=\(.c.path):\(.c.line)"'; }
# ov_json <key>: {<key>: the payload's overview + the comments placed in it, + the review marker}.
ov_json() {
    placed_now | jq -c -s --slurpfile p "$F" --arg k "$1" --arg m "$RM" "$JQ_FINDINGS$JQ_PLACE$JQ_WITH_MOVED"'
        [.[] | select(.p.kind == "overview") | .c] as $mv | {($k): (($p[0].body | with_moved($mv)) + $m)}'
}
cmd_post() {
    parse_args "$@"; post_init
    F=$(req payload); [ -s "$F" ] || die 1 "open-pr.sh post: payload file missing/empty"
    jq -e -n 'input | .body and .commit_id and (.comments | type == "array")' "$F" >/dev/null 2>&1 \
        || die 1 "open-pr.sh post: payload must carry body, commit_id, comments[]"
    # GitHub refuses a second pending review; GitLab's publish would send old draft notes out too.
    pending_draft > "$TMPD/pending.json"
    if [ -s "$TMPD/pending.json" ]; then
        jq -r '"draft_id=\(.id)", "commit=\(.commit)", "ours=\(.ours)", "overview=\(.overview)"' "$TMPD/pending.json"
        die 8 "open-pr.sh post: an unpublished review of yours already sits on PR $N; nothing was posted"
    fi
    RM=$(review_stamp)
    place_all
    case "$V" in
        github)
            # The review carries the line comments; a file comment is a thread GraphQL adds to that
            # pending review (REST takes `subject_type: "file"` on a standalone comment only).
            ov_json body > "$TMPD/gh.body.json"
            jq -c -s --slurpfile p "$F" --slurpfile b "$TMPD/gh.body.json" '$p[0] + $b[0]
                + {comments: [.[] | select(.p.kind == "line") | .c + {path: .p.new_path}]}' "$TMPD/placed" > "$TMPD/gh.review.json"
            gh api -X POST "repos/$OWNER/$REPO/pulls/$N/reviews" --input "$TMPD/gh.review.json" > "$TMPD/gh.review.out" \
                || { post_error_hint; exit 1; }
            id=$(jq -r '.id' "$TMPD/gh.review.out"); check_ident '^[0-9]+$' "$id"
            jq -c 'select(.p.kind == "file")' "$TMPD/placed" > "$TMPD/files"
            while IFS= read -r line; do
                printf '%s\n' "$line" | jq -c --slurpfile r "$TMPD/gh.review.out" "$JQ_PLACE"'{query: "mutation($r:ID!,$p:String!,$b:String!){addPullRequestReviewThread(input:{pullRequestReviewId:$r,path:$p,body:$b,subjectType:FILE}){thread{comments(first:1){nodes{pullRequestReview{databaseId}}}}}}",
                    variables: {r: $r[0].node_id, p: .p.new_path, b: (.c | anchored)}}' > "$TMPD/gh.thread.json"
                # judged by the thread it answers, not the exit code: no thread = refused, nothing created
                gh api -X POST graphql --input "$TMPD/gh.thread.json" > "$TMPD/gh.thread.out" < /dev/null || :
                t=$(jq -r '.data.addPullRequestReviewThread.thread.comments.nodes[0].pullRequestReview.databaseId // "none"' \
                    "$TMPD/gh.thread.out" 2>/dev/null) || t=none
                if [ "${t:-none}" = none ]; then
                    refuse "$line"
                elif [ "$t" != "$id" ]; then
                    die 1 "open-pr.sh post: GitHub put a file comment on $(printf '%s' "$line" | jq -r '.c.path') outside pending review $id"
                fi
            done < "$TMPD/files"
            if [ -s "$TMPD/refused" ]; then
                ov_json body > "$TMPD/gh.body.json"
                gh api -X PUT "repos/$OWNER/$REPO/pulls/$N/reviews/$id" --input "$TMPD/gh.body.json" >/dev/null \
                    || die 1 "open-pr.sh post: GitHub refused a file comment and the overview could not take it; pending review $id lacks: $(jq -r '"\(.c.path):\(.c.line)"' "$TMPD/refused" | tr '\n' ' ')"
            fi
            moves
            printf 'review_id=%s\nstate=PENDING\n' "$id" ;;
        gitlab)
            gl_mr_cached "$N" | jq '.diff_refs' > "$TMPD/gl.refs"
            # One draft per line comment, then per file comment, then the overview. A file position
            # GitLab refuses (older than file-level comments) moves that finding into the overview.
            jq -c --slurpfile refs "$TMPD/gl.refs" "$JQ_PLACE$JQ_ANCHOR"'select(.p.kind != "overview")
                | {kind: .p.kind, rec: ., note: (if .p.kind == "line" then .c.body else .c | anchored end),
                   position: gl_position(if .p.kind == "line" then "text" else "file" end; $refs[0])}' \
                "$TMPD/placed" > "$TMPD/gl.all"
            for k in line file; do
                jq -c --arg k "$k" 'select(.kind == $k)' "$TMPD/gl.all" | while IFS= read -r line; do
                    printf '%s\n' "$line" | jq -c '{note, position}' > "$TMPD/gl.note.json"
                    if ! glab api -X POST -H "Content-Type: application/json" \
                        "projects/$GL_PROJ/merge_requests/$N/draft_notes" --input "$TMPD/gl.note.json" >/dev/null < /dev/null; then
                        [ "$k" = file ] || { post_error_hint; exit 1; }
                        refuse "$(printf '%s\n' "$line" | jq -c '.rec')"
                    fi
                done || exit 1
            done
            ov_json note > "$TMPD/gl.note.json"
            glab api -X POST -H "Content-Type: application/json" \
                "projects/$GL_PROJ/merge_requests/$N/draft_notes" --input "$TMPD/gl.note.json" >/dev/null \
                || { post_error_hint; exit 1; }
            moves
            printf 'state=DRAFT_NOTES\n' ;;
        bitbucket)
            # No draft stage exists: nothing reaches the PR here. The payload
            # file is the unpublished review; publish places and sends it.
            moves
            printf 'state=UNPUBLISHED_LOCAL\n' ;;
    esac
}
# comment: line comments posted one by one, visible at once, never added to the posted review — for findings added
# after the review went out. A comment whose line is in no hunk is not posted: `moved_to_overview=`.
cmd_comment() {
    parse_args "$@"; post_init
    F=$(req payload); [ -s "$F" ] || die 1 "open-pr.sh comment: payload file missing/empty"
    jq -e -n 'input | .commit_id and (.comments | type == "array")' "$F" >/dev/null 2>&1 \
        || die 1 "open-pr.sh comment: payload must carry commit_id, comments[]"
    place_all
    jq -r 'select(.p.kind != "line") | "moved_to_overview=\(.c.path):\(.c.line)"' "$TMPD/placed"
    case "$V" in
        github) Q='{body: .c.body, commit_id: $p[0].commit_id, path: .p.new_path, line: .c.line, side: .c.side}' ;;
        gitlab)
            gl_mr_cached "$N" | jq '.diff_refs' > "$TMPD/gl.refs"
            Q='{body: .c.body, position: gl_position("text"; $refs[0])}' ;;
        bitbucket) Q='{content: {raw: .c.body}, inline: bb_inline}' ;;
    esac
    [ -s "$TMPD/gl.refs" ] || printf 'null\n' > "$TMPD/gl.refs"
    jq -c 'select(.p.kind == "line")' "$TMPD/placed" > "$TMPD/cm.lines"
    while IFS= read -r line; do
        printf '%s\n' "$line" | jq -c --slurpfile p "$F" --slurpfile refs "$TMPD/gl.refs" "$JQ_ANCHOR$Q" > "$TMPD/cm.part.json"
        case "$V" in
            github) gh api -X POST "repos/$OWNER/$REPO/pulls/$N/comments" --input "$TMPD/cm.part.json" > "$TMPD/cm.out" < /dev/null ;;
            gitlab) glab api -X POST -H "Content-Type: application/json" \
                        "projects/$GL_PROJ/merge_requests/$N/discussions" --input "$TMPD/cm.part.json" > "$TMPD/cm.out" < /dev/null ;;
            bitbucket) bb_curl -X POST -H "Content-Type: application/json" \
                        "$BB_API/pullrequests/$N/comments" --data @"$TMPD/cm.part.json" > "$TMPD/cm.out" < /dev/null ;;
        esac || { post_error_hint; err "open-pr.sh comment: posting is one request per comment and failed part-way: the inline= lines printed landed; re-post only what is missing (no bulk undo)."; exit 1; }
        # GitLab answers with the discussion; its first note is the comment
        id=$(jq -r '.notes[0].id // .id' "$TMPD/cm.out"); check_ident '^[0-9]+$' "$id"
        printf '%s\n' "$line" | jq -r --arg id "$id" '"inline=\(.c.path):\(.c.line) id=\($id)"'
    done < "$TMPD/cm.lines"
}
# Deletes the draft `post` exit 8 named, while it is still that one and this plugin's.
cmd_discard() {
    parse_args "$@"; post_init
    I=$(req draft_id); check_ident '^[0-9]+(,[0-9]+)*$' "$I"
    case "$V" in bitbucket) printf 'NO-EQUIVALENT\n'; return 0 ;; esac
    pending_draft > "$TMPD/pending.json"
    [ "$(jq -r '.id' "$TMPD/pending.json")" = "$I" ] \
        || die 1 "open-pr.sh discard: PR $N no longer holds draft $I; run post again to see what it holds"
    [ "$(jq -r '.ours' "$TMPD/pending.json")" = true ] \
        || die 1 "open-pr.sh discard: draft $I is not this plugin's; only its author publishes or discards it"
    case "$V" in
        github) gh api -X DELETE "repos/$OWNER/$REPO/pulls/$N/reviews/$I" > /dev/null ;;
        gitlab)
            for d in $(printf '%s' "$I" | tr ',' ' '); do
                glab api -X DELETE "projects/$GL_PROJ/merge_requests/$N/draft_notes/$d" > /dev/null
            done ;;
    esac
    printf 'DISCARDED\n'
}
# GitLab's bulk_publish can fail (HTTP 500) after publishing part of the drafts and leave every one of
# them listed, so a blind retry posts the published ones twice. A draft is "already published" when the
# caller's notes after their newest overview that is not itself a draft (an earlier review's) hold one
# with its body (GitLab strips \r and trailing whitespace) at its path and line.
# Two identical drafts on one line share one twin: counting matches per key would tell them apart.
JQ_GL_TWINS='def norm: (. // "") | gsub("\r"; "") | sub("\\s+$"; "");
    def at: [(.position.new_path // null), (.position.new_line // .position.old_line // null)];
    ($d[0] | map([(.note | norm)] + at)) as $dk
    | [.[] | select(.system != true and .author.username == $me) | {id, body, k: ([(.body | norm)] + at)}] as $mine
    | ([$mine[] | select((.body // "") | marked("review")) | select(.k as $k | $dk | index([$k]) | not) | .id] | max // 0) as $prev
    | [$mine[] | select(.id > $prev) | .k] as $ck
    | [$d[0][] | select(([(.note | norm)] + at) as $k | $ck | index([$k])) | .id]'
# A listing that fails fails the call: read as empty, it would say every draft is published.
gl_list() {
    glab api --paginate "projects/$GL_PROJ/merge_requests/$N/$1?per_page=100" > "$TMPD/gl.list" \
        && jq -c -s '[.[] | .[]? | objects]' "$TMPD/gl.list"
}
# $1 = drafts file, $2 = notes file -> the ids of those drafts already published, one per line
gl_twins() { jq -r --slurpfile d "$1" --arg me "$ME" "$JQ_MARKED$JQ_GL_TWINS"' | .[]' "$2"; }
gl_publish() {
    ME=$(ctx_account)
    gl_list draft_notes > "$TMPD/pub.drafts"
    [ "$(jq 'length' "$TMPD/pub.drafts")" != 0 ] || { printf 'PUBLISHED\n'; return 0; }
    cp "$TMPD/pub.drafts" "$TMPD/pub.first"
    gl_list notes > "$TMPD/pub.notes"
    if [ -z "$(gl_twins "$TMPD/pub.drafts" "$TMPD/pub.notes")" ]; then
        rc=0; glab api -X POST "projects/$GL_PROJ/merge_requests/$N/draft_notes/bulk_publish" >/dev/null || rc=$?
        gl_list draft_notes > "$TMPD/pub.drafts"
        if [ "$rc" = 0 ] && [ "$(jq 'length' "$TMPD/pub.drafts")" = 0 ]; then printf 'PUBLISHED\n'; return 0; fi
        err "open-pr.sh publish: bulk_publish failed or left drafts behind; publishing what is missing one by one"
        gl_list notes > "$TMPD/pub.notes"
    fi
    # Reconcile, in the order post wrote the drafts: a published one's draft is deleted, the rest
    # published alone. A failed call is left to the listing after the loop to report.
    gl_twins "$TMPD/pub.drafts" "$TMPD/pub.notes" > "$TMPD/pub.twins"
    : > "$TMPD/pub.now"; : > "$TMPD/pub.dropped"
    for d in $(jq -r 'sort_by(.id) | .[].id' "$TMPD/pub.drafts"); do
        check_ident '^[0-9]+$' "$d"
        if grep -qx "$d" "$TMPD/pub.twins"; then
            glab api -X DELETE "projects/$GL_PROJ/merge_requests/$N/draft_notes/$d" >/dev/null && echo "$d" >> "$TMPD/pub.dropped" || :
        else
            glab api -X PUT "projects/$GL_PROJ/merge_requests/$N/draft_notes/$d/publish" >/dev/null && echo "$d" >> "$TMPD/pub.now" || :
        fi
    done
    gl_list draft_notes > "$TMPD/pub.left"
    gl_list notes > "$TMPD/pub.notes"
    # lost: a draft gone with no note of its own — GitLab answered its publish but showed nothing
    jq -c --slurpfile left "$TMPD/pub.left" '[.[] | select(.id as $i | $left[0] | map(.id) | index($i) | not)]' \
        "$TMPD/pub.first" > "$TMPD/pub.gone"
    gl_twins "$TMPD/pub.gone" "$TMPD/pub.notes" > "$TMPD/pub.landed"
    jq -r --rawfile now "$TMPD/pub.now" --rawfile dropped "$TMPD/pub.dropped" --rawfile landed "$TMPD/pub.landed" \
        --slurpfile left "$TMPD/pub.left" '
        def ids($s): $s | split("\n") | map(select(. != ""));
        def lst: map(tostring) | join(",");
        ($landed | ids(.)) as $ok
        | "published_now=\(ids($now) | lst)", "duplicates_dropped=\(ids($dropped) | lst)",
          "remaining=\($left[0] | map(.id) | lst)",
          "lost=\([.[] | select((.id | tostring) as $i | ids($dropped) + $ok | index([$i]) | not)
                     | "\(.id)@\(.position.new_path // "overview"):\(.position.new_line // .position.old_line // "")"] | join(","))"' \
        "$TMPD/pub.gone" > "$TMPD/pub.report"
    cat "$TMPD/pub.report"
    if grep -qx 'remaining=' "$TMPD/pub.report" && grep -qx 'lost=' "$TMPD/pub.report"; then printf 'PUBLISHED\n'; return 0; fi
    err "hint: publish is incomplete — remaining = drafts still unpublished (a re-run publishes only those, never a note twice); lost = drafts GitLab dropped without a note."
    exit 1
}
cmd_publish() {
    parse_args "$@"; post_init; RM=$(review_stamp)
    case "$V" in
        github)
            RID=$(req review_id); check_ident '^[0-9]+$' "$RID"
            gh api -X POST "repos/$OWNER/$REPO/pulls/$N/reviews/$RID/events" -f event="COMMENT" --jq '.state' ;;
        gitlab) gl_publish ;;
        bitbucket)
            F=$(req payload)
            place_all
            ov_json raw | jq -c '{content: {raw: .raw}}' > "$TMPD/bb.part.json"
            bb_curl -X POST -H "Content-Type: application/json" \
                "$BB_API/pullrequests/$N/comments" --data @"$TMPD/bb.part.json" > "$TMPD/bb.out" \
                || { post_error_hint; exit 1; }
            ov=$(jq -r '.id' "$TMPD/bb.out"); check_ident '^[0-9]+$' "$ov"
            printf 'posted overview id=%s\n' "$ov"
            # A path-only inline comment Bitbucket refuses joins the overview, edited in place.
            jq -c 'select(.p.kind != "overview")' "$TMPD/placed" > "$TMPD/bb.parts"
            while IFS= read -r line; do
                printf '%s\n' "$line" | jq -c "$JQ_PLACE$JQ_ANCHOR"'if .p.kind == "line"
                    then {content: {raw: .c.body}, inline: bb_inline}
                    else {content: {raw: (.c | anchored)}, inline: {path: .p.new_path}} end' > "$TMPD/bb.part.json"
                k=$(printf '%s\n' "$line" | jq -r '.p.kind')
                if bb_curl -X POST -H "Content-Type: application/json" \
                    "$BB_API/pullrequests/$N/comments" --data @"$TMPD/bb.part.json" > "$TMPD/bb.out" < /dev/null; then
                    jq -r --arg k "$k" '"posted \($k)-comment id=\(.id)"' "$TMPD/bb.out"
                elif [ "$k" = file ]; then
                    refuse "$line"
                else
                    post_error_hint; err "publishing is one request per part and failed part-way: run verify, re-post only what is missing."; exit 1
                fi
            done < "$TMPD/bb.parts"
            if [ -s "$TMPD/refused" ]; then
                ov_json raw | jq -c '{content: {raw: .raw}}' > "$TMPD/bb.part.json"
                bb_curl -X PUT -H "Content-Type: application/json" \
                    "$BB_API/pullrequests/$N/comments/$ov" --data @"$TMPD/bb.part.json" > /dev/null \
                    || die 1 "open-pr.sh publish: Bitbucket refused a file comment and the overview could not take it; missing: $(jq -r '"\(.c.path):\(.c.line)"' "$TMPD/refused" | tr '\n' ' ')"
                jq -r '"moved_to_overview=\(.c.path):\(.c.line)"' "$TMPD/refused"
            fi
            printf 'PUBLISHED\n' ;;
    esac
}
# Last line `url=<the review overview>` once it is on the PR: GitHub's review, else the newest
# overview-level comment whose body is the payload's (--payload). Before it, once published,
# `counts=<json>` (labelled): that review's own findings, its line comments plus its overview body;
# no line when they cannot be read.
cmd_post_verify() {
    parse_args "$@"; post_init
    P=$(arg payload); [ -z "$P" ] || [ -s "$P" ] || die 1 "open-pr.sh post-verify: payload file missing/empty"
    case "$V" in
        github)
            RID=$(req review_id); check_ident '^[0-9]+$' "$RID"
            gh api "repos/$OWNER/$REPO/pulls/$N/reviews/$RID" > "$TMPD/pv.json"
            jq -c '{id, state}' "$TMPD/pv.json"
            jq -r 'select(.state != "PENDING") | .html_url // empty' "$TMPD/pv.json" > "$TMPD/pv.url"
            if [ -s "$TMPD/pv.url" ] && gh api --paginate "repos/$OWNER/$REPO/pulls/$N/reviews/$RID/comments?per_page=100" > "$TMPD/pv.cm" 2>/dev/null; then
                jq -r -c -s --slurpfile r "$TMPD/pv.json" "$JQ_FINDINGS"'[.[][] | .body // ""] + [$r[0].body // ""] | labelled
                    | "counts=" + tojson' "$TMPD/pv.cm" || true
            fi ;;
        gitlab)
            left=$(glab api "projects/$GL_PROJ/merge_requests/$N/draft_notes" | jq 'length')
            if [ "$left" = 0 ]; then printf 'PUBLISHED\n'; else printf 'UNPUBLISHED draft_notes=%s\n' "$left"; fi
            if [ "$left" = 0 ]; then
                glab api "projects/$GL_PROJ/merge_requests/$N/notes?sort=desc&order_by=created_at&per_page=100" > "$TMPD/pv.notes"
                # no payload (an earlier draft published as it was), or an overview `post` added moved
                # findings to: the newest overview this plugin stamped
                id=""
                if [ -n "$P" ]; then
                    id=$(jq -r --slurpfile p "$P" --arg m "$(marker_text review)" '($p[0].body | sub("\\s+$"; "")) as $b
                        | [.[] | select(.system != true and .position == null
                                        and ((.body // "") | sub("\\s+$"; "") | rtrimstr($m) | sub("\\s+$"; "")) == $b)][0].id // empty' "$TMPD/pv.notes")
                fi
                if [ -z "$id" ]; then
                    id=$(jq -r "$JQ_MARKED"'[.[] | select(.system != true and .position == null and ((.body // "") | marked("review")))][0].id // empty' "$TMPD/pv.notes")
                fi
                [ -z "$id" ] || { check_ident '^[0-9]+$' "$id"; gl_mr_cached "$N" | jq -r --arg id "$id" '.web_url // empty | . + "#note_" + $id' > "$TMPD/pv.url"; }
                # its notes: every one after the plugin's previous overview — a bulk publish posts the drafts in the
                # order post wrote them, overview last, but publish's one-by-one recovery posts findings after it.
                # That previous overview past this 100-note page ⇒ the window is unknown, no count.
                [ -z "$id" ] || jq -r --argjson id "$id" "$JQ_MARKED$JQ_FINDINGS"'
                    [.[] | select(.system != true and .position == null and .id < $id and ((.body // "") | marked("review"))) | .id] as $older
                    | select($older != [] or length < 100) | ($older | max // 0) as $prev
                    | [.[] | select(.system != true and .id > $prev) | .body // ""] | labelled
                    | "counts=" + tojson' "$TMPD/pv.notes" || true
            fi ;;
        bitbucket)
            M=$(req marker)
            bb_paged "$BB_API/pullrequests/$N/comments?pagelen=100&fields=next,values.id,values.content.raw,values.inline,values.deleted,values.links.html.href" \
                ".values[] | select(.deleted != true) | @json" > "$TMPD/pv.rows"
            found=$(jq -c --arg m "$M" 'select(.content.raw | contains($m)) | {id, path: .inline.path, line: (.inline.to // .inline.from)}' "$TMPD/pv.rows")
            if [ -n "$found" ]; then printf '%s\n' "$found"; else printf 'NOTHING-POSTED (no comment carries the marker)\n'; fi
            # an overview publish added a finding to no longer equals the payload's: the newest stamped one
            [ -z "$P" ] || jq -r -s --slurpfile p "$P" --arg m "$(marker_text review)" "$JQ_MARKED"'($p[0].body | sub("\\s+$"; "")) as $b
                | [.[] | select(.inline == null)] as $top
                | ([$top[] | select((.content.raw // "") | sub("\\s+$"; "") | rtrimstr($m) | sub("\\s+$"; "") == $b)] | last)
                  // ([$top[] | select((.content.raw // "") | marked("review"))] | last)
                | .links.html.href // empty' \
                "$TMPD/pv.rows" > "$TMPD/pv.url" ;;
    esac
    u=$(head -n 1 "$TMPD/pv.url" 2>/dev/null || true)
    if printf '%s' "$u" | grep -Eq '^https://[^[:space:]]+$'; then printf 'url=%s\n' "$u"; fi
}

# -------------------------------------------------------------- thread ----
# reply_post <body file> <kind> <comment id> <thread id> -> new comment's JSON in $TMPD/reply.out.
# GitLab replies to the DISCUSSION (not a note id), or top-level with no thread. GitHub takes no
# reply to a reply: a thread id there is the thread's root review comment, replied to instead.
# Bodies travel via files: argv is readable through `ps`, and the text quotes the PR.
reply_post() {
    case "$V" in
        github)
            jq -Rs '{body: .}' "$1" > "$TMPD/reply.json"
            if [ "$2" = line ]; then
                to="${4:-$3}"; check_ident '^[0-9]+$' "$to"
                gh api -X POST "repos/$OWNER/$REPO/pulls/$N/comments/$to/replies" --input "$TMPD/reply.json" > "$TMPD/reply.out"
            else
                gh api -X POST "repos/$OWNER/$REPO/issues/$N/comments" --input "$TMPD/reply.json" > "$TMPD/reply.out"
            fi ;;
        gitlab)
            jq -Rs '{body: .}' "$1" > "$TMPD/reply.json"
            [ -z "$4" ] || check_ident '^[A-Za-z0-9_-]+$' "$4"
            if [ -n "$4" ]; then ep="merge_requests/$N/discussions/$4/notes"; else ep="merge_requests/$N/notes"; fi
            glab api -X POST -H "Content-Type: application/json" \
                "projects/$GL_PROJ/$ep" --input "$TMPD/reply.json" > "$TMPD/reply.out" ;;
        bitbucket)
            check_ident '^[0-9]+$' "$3"
            jq -Rs -c '{content: {raw: .}, parent: {id: '"$3"'}}' "$1" > "$TMPD/reply.json"
            bb_curl -X POST -H "Content-Type: application/json" \
                "$BB_API/pullrequests/$N/comments" --data @"$TMPD/reply.json" > "$TMPD/reply.out" ;;
    esac
}
cmd_reply() {
    parse_args "$@"; post_init
    F=$(req body_file); [ -s "$F" ] || die 1 "open-pr.sh reply: body file missing/empty"
    CID=$(arg comment_id); KIND=$(arg kind); [ -n "$KIND" ] || KIND=line
    # GitLab: the caller maps the comment to its thread via the "Review threads" section
    case "$V" in gitlab) T=$(req thread_id) ;; github) T=$(arg thread_id) ;; bitbucket) T="" ;; esac
    reply_post "$F" "$KIND" "$CID" "$T"
    jq -r '.id' "$TMPD/reply.out"
}
cmd_resolve() {
    parse_args "$@"; post_init
    T=$(req thread_id)
    case "$V" in
        github) gh api graphql -f query='mutation($t:ID!){resolveReviewThread(input:{threadId:$t}){thread{id isResolved}}}' -f t="$T" --jq '.data.resolveReviewThread.thread.isResolved' ;;
        gitlab) glab api -X PUT "projects/$GL_PROJ/merge_requests/$N/discussions/$T?resolved=true" >/dev/null && printf 'true\n' ;;
        bitbucket) check_ident '^[0-9]+$' "$T"; bb_curl -X POST "$BB_API/pullrequests/$N/comments/$T/resolve" >/dev/null && printf 'true\n' ;;
    esac
}
cmd_react() {
    parse_args "$@"; post_init
    CID=$(req comment_id); E=$(req emoji); KIND=$(arg kind); [ -n "$KIND" ] || KIND=line
    check_ident '^[0-9]+$' "$CID"; check_ident '^(\+1|heart|hooray|rocket|confused|eyes)$' "$E"
    check_ident '^(line|top)$' "$KIND"
    case "$V" in
        github)
            # a diff comment and a conversation comment are separate id spaces
            if [ "$KIND" = line ]; then
                gh api -X POST "repos/$OWNER/$REPO/pulls/comments/$CID/reactions" -f content="$E" --jq '.id'
            else
                gh api -X POST "repos/$OWNER/$REPO/issues/comments/$CID/reactions" -f content="$E" --jq '.id'
            fi ;;
        gitlab) glab api -X POST "projects/$GL_PROJ/merge_requests/$N/notes/$CID/award_emoji" -f name="$E" | jq -r '.id' ;;
        bitbucket) printf 'NO-EQUIVALENT\n' ;;
    esac
}
# ------------------------------------------------------- edit / delete ----
# Only a comment this plugin posted, from the caller's account: its last non-blank line, outside a
# quote and a code fence, ends with one of the markers `marker`/`post` write, in either vendor form. A
# person's own comment quoting a finding (`> …<!-- bot-finding -->`) is not one, though the plugin
# posts under that person's account.
JQ_OURS='def ours: (reduce (split("\n")[] | sub("\r$"; "")) as $l ({f: false, last: null};
        if ($l | test("^\\s*(```|~~~)")) then .f = (.f | not) | .last = null
        elif ($l | test("^\\s*$")) then .
        else .last = (if .f then null else $l end) end)).last
    | . != null and (test("^\\s*>") | not)
      and test("(<!--\\s*bot-|^ {0,3}\\[bot-)(finding|review|reply|claim:[0-9]+|report:[0-9]+)(\\s*-->|\\]:\\s*#)\\s*$");'
# cm_get: comment $CID as {pr, user, body, state} in $TMPD/cm.json. GitHub ids span the repo: pr names
# the PR it is on. A GitLab draft note is listed to its author alone: its user is the caller.
cm_get() {
    case "$V/$KIND" in
        github/line) gh api "repos/$OWNER/$REPO/pulls/comments/$CID" \
                       | jq '{pr: (.pull_request_url // "" | split("/") | last), user: .user.login, body: (.body // ""), state: null}' ;;
        github/top) gh api "repos/$OWNER/$REPO/issues/comments/$CID" \
                       | jq '{pr: (.issue_url // "" | split("/") | last), user: .user.login, body: (.body // ""), state: null}' ;;
        github/review) gh api "repos/$OWNER/$REPO/pulls/$N/reviews/$CID" \
                       | jq --arg n "$N" '{pr: $n, user: .user.login, body: (.body // ""), state}' ;;
        gitlab/draft) glab api "projects/$GL_PROJ/merge_requests/$N/draft_notes/$CID" \
                       | jq --arg n "$N" --arg me "$ME" '{pr: $n, user: $me, body: (.note // ""), state: null}' ;;
        gitlab/*) glab api "projects/$GL_PROJ/merge_requests/$N/notes/$CID" \
                       | jq --arg n "$N" '{pr: (if .system then null else $n end), user: .author.username, body: (.body // ""), state: null}' ;;
        bitbucket/*) bb_curl "$BB_API/pullrequests/$N/comments/$CID?fields=user.nickname,content.raw,deleted" \
                       | jq --arg n "$N" '{pr: (if .deleted then null else $n end), user: .user.nickname, body: (.content.raw // ""), state: null}' ;;
    esac > "$TMPD/cm.json"
}
# cm_init <op>: validates, then refuses (exit 1, nothing sent) unless comment C is the caller's and this plugin's.
cm_init() {
    post_init
    CID=$(req comment_id); KIND=$(arg kind); [ -n "$KIND" ] || KIND=line
    check_ident '^[0-9]+$' "$CID"; check_ident '^(line|top|review|draft)$' "$KIND"
    case "$V/$KIND" in
        github/draft) die 1 "open-pr.sh $1: a pending GitHub review's line comments are not covered; --kind review edits its body, discard deletes it" ;;
        bitbucket/draft) printf 'NO-EQUIVALENT\n'; exit 0 ;;
    esac
    ME=$(ctx_account)
    [ "$ME" != UNKNOWN ] || die 1 "open-pr.sh $1: the account is UNKNOWN (a workspace token), so no comment can be shown to be yours; nothing was sent"
    cm_get || die 1 "open-pr.sh $1: could not read $KIND comment $CID on PR $N; nothing was sent"
    jq -e --arg n "$N" --arg me "$ME" "$JQ_OURS"'.pr == $n and .user == $me and (.body | ours)' "$TMPD/cm.json" >/dev/null \
        || die 1 "open-pr.sh $1: comment $CID is not this plugin's own on PR $N (another account's, or no marker of its own); nothing was sent"
}
# edit: F replaces the body. F not ending with a marker of its own keeps the old body's marker line, so
# the comment stays known as this plugin's.
cmd_edit() {
    parse_args "$@"
    F=$(req body_file); [ -s "$F" ] || die 1 "open-pr.sh edit: body file missing/empty"
    cm_init edit
    jq -n --rawfile new "$F" --slurpfile old "$TMPD/cm.json" "$JQ_OURS"'
        ($new | sub("\\s+$"; "")) as $b
        | if ($b | ours) then $b
          else $b + "\n\n" + ($old[0].body | sub("\\s+$"; "") | split("\n") | last | sub("\r$"; "")) end' > "$TMPD/cm.body"
    case "$V/$KIND" in
        github/*) jq -c '{body: .}' "$TMPD/cm.body" > "$TMPD/cm.req" ;;
        gitlab/draft) jq -c '{note: .}' "$TMPD/cm.body" > "$TMPD/cm.req" ;;
        gitlab/*) jq -c '{body: .}' "$TMPD/cm.body" > "$TMPD/cm.req" ;;
        bitbucket/*) jq -c '{content: {raw: .}}' "$TMPD/cm.body" > "$TMPD/cm.req" ;;
    esac
    case "$V/$KIND" in
        github/line) gh api -X PATCH "repos/$OWNER/$REPO/pulls/comments/$CID" --input "$TMPD/cm.req" > /dev/null ;;
        github/top) gh api -X PATCH "repos/$OWNER/$REPO/issues/comments/$CID" --input "$TMPD/cm.req" > /dev/null ;;
        github/review) gh api -X PUT "repos/$OWNER/$REPO/pulls/$N/reviews/$CID" --input "$TMPD/cm.req" > /dev/null ;;
        gitlab/draft) glab api -X PUT -H "Content-Type: application/json" "projects/$GL_PROJ/merge_requests/$N/draft_notes/$CID" --input "$TMPD/cm.req" > /dev/null ;;
        gitlab/*) glab api -X PUT -H "Content-Type: application/json" "projects/$GL_PROJ/merge_requests/$N/notes/$CID" --input "$TMPD/cm.req" > /dev/null ;;
        bitbucket/*) bb_curl -X PUT -H "Content-Type: application/json" "$BB_API/pullrequests/$N/comments/$CID" --data @"$TMPD/cm.req" > /dev/null ;;
    esac
    printf 'EDITED %s\n' "$CID"
}
cmd_delete() {
    parse_args "$@"
    cm_init delete
    case "$V/$KIND" in
        github/line) gh api -X DELETE "repos/$OWNER/$REPO/pulls/comments/$CID" > /dev/null ;;
        github/top) gh api -X DELETE "repos/$OWNER/$REPO/issues/comments/$CID" > /dev/null ;;
        github/review)
            # a submitted review stays: GitHub deletes only a pending one
            [ "$(jq -r '.state' "$TMPD/cm.json")" = PENDING ] || { printf 'NO-EQUIVALENT\n'; return 0; }
            gh api -X DELETE "repos/$OWNER/$REPO/pulls/$N/reviews/$CID" > /dev/null ;;
        gitlab/draft) glab api -X DELETE "projects/$GL_PROJ/merge_requests/$N/draft_notes/$CID" > /dev/null ;;
        gitlab/*) glab api -X DELETE "projects/$GL_PROJ/merge_requests/$N/notes/$CID" > /dev/null ;;
        bitbucket/*) bb_curl -X DELETE "$BB_API/pullrequests/$N/comments/$CID" > /dev/null ;;
    esac
    printf 'DELETED %s\n' "$CID"
}
# ---------------------------------------------------------------- claim ----
# Several machines may watch one repo: a reply carrying the claim marker for the trigger comment
# is the lock. The EARLIEST (created_at, then id) wins — an order every machine computes alike.
# A loser deletes its own reply, so one claim stays visible.
# claim_rows: every PR comment as {id, user, created_at, body, kind, thread}, one JSON line each;
# thread = what `reply --thread-id` takes to answer in the same thread (GitHub: the root review
# comment; GitLab: the discussion), else null.
claim_norm() {
    case "$V" in
        github)    printf '%s' '{id, user: .user.login, created_at, body: (.body // ""),
                                 kind: (if .pull_request_url then "line" else "top" end),
                                 thread: (.in_reply_to_id // null | if . then tostring else . end)}' ;;
        gitlab)    printf '%s' '{id, user: .author.username, created_at, body: (.body // ""),
                                 kind: (if .type == "DiffNote" or .position != null then "line" else "top" end), thread: $tid}' ;;
        bitbucket) printf '%s' '{id, user: .user.nickname, created_at: .created_on, body: (.content.raw // ""),
                                 kind: (if .inline != null then "line" else "top" end), thread: null}' ;;
    esac
}
claim_rows() {
    case "$V" in
        github)
            gh api --paginate "repos/$OWNER/$REPO/issues/$N/comments?per_page=100" > "$TMPD/claim.page"
            jq -c ".[] | $(claim_norm)" "$TMPD/claim.page"
            gh api --paginate "repos/$OWNER/$REPO/pulls/$N/comments?per_page=100" > "$TMPD/claim.page"
            jq -c ".[] | $(claim_norm)" "$TMPD/claim.page" ;;
        gitlab)
            glab api --paginate "projects/$GL_PROJ/merge_requests/$N/discussions?per_page=100" > "$TMPD/claim.page"
            jq -c ".[] | .id as \$tid | .notes[]? | select(.system != true) | $(claim_norm)" "$TMPD/claim.page" ;;
        bitbucket)
            bb_paged "$BB_API/pullrequests/$N/comments?pagelen=100&fields=next,values.id,values.content.raw,values.user.nickname,values.created_on,values.inline,values.deleted" \
                ".values[] | select(.deleted != true) | $(claim_norm) | @json" ;;
    esac
}
# claims: the trigger ids a body's claim markers name, in either vendor form.
JQ_CLAIMS='def claims: [match("bot-claim:([0-9]+)(\\s*-->|\\]:)"; "g") | .captures[0].string];'
# claim_first <rows file>: "<id> <login>" of the earliest comment carrying bot-claim:$CID, or nothing.
claim_first() {
    jq -r -s --arg c "$CID" "$JQ_EPOCH$JQ_CLAIMS"'
        map(select(.body | claims | index([$c])))
        | sort_by([(.created_at | epoch), (.id | tonumber)]) | .[0] // empty | "\(.id) \(.user)"' "$1"
}
claim_delete() {   # $1 = our comment id
    check_ident '^[0-9]+$' "$1"
    case "$V" in
        github)
            if [ "$KIND" = line ]; then gh api -X DELETE "repos/$OWNER/$REPO/pulls/comments/$1" > /dev/null
            else gh api -X DELETE "repos/$OWNER/$REPO/issues/comments/$1" > /dev/null; fi ;;
        gitlab) glab api -X DELETE "projects/$GL_PROJ/merge_requests/$N/notes/$1" > /dev/null ;;
        bitbucket) bb_curl -X DELETE "$BB_API/pullrequests/$N/comments/$1" > /dev/null ;;
    esac
}
cmd_claim() {
    parse_args "$@"; post_init
    CID=$(req comment_id); KIND=$(req kind); F=$(req body_file); T=$(arg thread_id)
    check_ident '^[0-9]+$' "$CID"; check_ident '^(line|top)$' "$KIND"
    [ -s "$F" ] || die 1 "open-pr.sh claim: body file missing/empty"
    claim_rows > "$TMPD/claim.before"
    first=$(claim_first "$TMPD/claim.before")
    [ -z "$first" ] || { printf 'taken %s\n' "${first#* }"; return 0; }
    trigger_reply claim "$F" > "$TMPD/claim.body"
    reply_post "$TMPD/claim.body" "$KIND" "$CID" "$T" \
        || die 1 "open-pr.sh claim: could not post the claim reply on comment $CID"
    mine=$(jq -r '.id' "$TMPD/reply.out")
    check_ident '^[0-9]+$' "$mine"
    # our own reply joins the listing even before the vendor lists it
    claim_rows > "$TMPD/claim.after"
    jq -c --arg tid "$T" "$(claim_norm)" "$TMPD/reply.out" >> "$TMPD/claim.after"
    jq -c -s 'unique_by(.id) | .[]' "$TMPD/claim.after" > "$TMPD/claim.rows"
    first=$(claim_first "$TMPD/claim.rows")
    if [ "${first%% *}" = "$mine" ]; then printf 'claimed %s\n' "$mine"; return 0; fi
    claim_delete "$mine" || err "open-pr.sh claim: could not delete the losing claim reply $mine — remove it by hand"
    printf 'taken %s\n' "${first#* }"
}
# trigger_reply <marker kind> <body file>: the reply to trigger $CID ($KIND), its marker last. A
# GitHub conversation comment has no thread: the request is quoted as GitHub's "Quote reply" does
# (20 lines at most), with its plain URL. It stays inside jq: attacker text never reaches the shell.
trigger_reply() {
    if [ "$V" = github ] && [ "$KIND" = top ]; then
        gh api "repos/$OWNER/$REPO/issues/comments/$CID" > "$TMPD/trigger.req" \
            && jq -r '(.html_url // "") as $u | (.body // "" | sub("\\s+$"; "") | split("\n")) as $l
                      | ($l[:20] + (if ($l | length) > 20 then ["…"] else [] end))
                      | map("> " + sub("\r$"; "")) + (if $u != "" then [">", "> " + $u] else [] end)
                      | join("\n") + "\n"' "$TMPD/trigger.req" \
            || :
    fi
    cat "$2"; printf '\n\n%s\n' "$(cmd_marker --vendor "$V" --kind "$1" --comment-id "$CID")"
}
# report: once per request, its review's result, replying to trigger C as `claim` did. A reply
# carrying C's report marker already (any machine, any earlier run) ⇒ `reported <its id>`, nothing
# posted; else `posted <id>`.
cmd_report() {
    parse_args "$@"; post_init
    CID=$(req comment_id); KIND=$(req kind); F=$(req body_file); T=$(arg thread_id)
    check_ident '^[0-9]+$' "$CID"; check_ident '^(line|top)$' "$KIND"
    [ -z "$T" ] || check_ident '^[A-Za-z0-9_-]+$' "$T"
    [ -s "$F" ] || die 1 "open-pr.sh report: body file missing/empty"
    claim_rows > "$TMPD/report.rows"
    old=$(jq -r -s --arg c "$CID" 'map(select(.body | test("bot-report:" + $c + "(\\s*-->|\\]:)"))) | .[0].id // empty' "$TMPD/report.rows")
    [ -z "$old" ] || { printf 'reported %s\n' "$old"; return 0; }
    trigger_reply report "$F" > "$TMPD/report.body"
    reply_post "$TMPD/report.body" "$KIND" "$CID" "$T" \
        || die 1 "open-pr.sh report: could not post the report reply on comment $CID"
    id=$(jq -r '.id' "$TMPD/reply.out"); check_ident '^[0-9]+$' "$id"
    printf 'posted %s\n' "$id"
}
# last-claim: where the newest claim on PR N answered its trigger C, as the reply that keeps a
# follow-up in that thread: {comment_id: C, kind, thread_id}; nothing when no claim exists.
cmd_last_claim() {
    parse_args "$@"; post_init
    claim_rows > "$TMPD/claim.rows"
    jq -c -s "$JQ_EPOCH$JQ_CLAIMS"'
        map(. as $r | (.body | claims | first) as $c | select($c != null) | $r + {trigger: $c})
        | sort_by([(.created_at | epoch), (.id | tonumber)]) | last // empty
        | {comment_id: .trigger, kind, thread_id: .thread}' "$TMPD/claim.rows"
}
cmd_account() { parse_args "$@"; vendor_init; ctx_account; }

# ------------------------------------------------------------ triggers ----
# Bodies are attacker-controlled and never leave jq — no shell variable ever holds one.
# ISO-8601 -> epoch seconds, fraction kept: the strict --since must not drop a comment in the
# same second.
JQ_EPOCH='def epoch:
    capture("^(?<d>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?<f>\\.[0-9]+)?(?<z>Z|[+-][0-9]{2}:?[0-9]{2})$") as $c
    | ($c.d + "Z" | fromdateiso8601)
      + (if $c.f then ("0" + $c.f | tonumber) else 0 end)
      - (if $c.z == "Z" then 0 else ($c.z | capture("(?<s>[+-])(?<h>[0-9]{2}):?(?<m>[0-9]{2})")
            | (if .s == "+" then 1 else -1 end) * ((.h | tonumber) * 3600 + (.m | tonumber) * 60)) end);'
# "Slow down", judged from the failed call's stderr (curl's includes the body `bb_paged` echoes).
# GitHub: 403/429 naming a rate limit (primary or secondary), or an exhausted
# X-RateLimit-Remaining; GitLab and Bitbucket: 429.
rate_limited() {   # $1 stderr file
    case "$V" in
        github) grep -Eiq 'x-ratelimit-remaining: *0([^0-9]|$)' "$1" \
                    || { grep -Eq 'HTTP (403|429)' "$1" && grep -Eiq 'rate limit' "$1"; } ;;
        gitlab) grep -Eq 'HTTP 429|(^|[^0-9])429 Too Many Requests' "$1" ;;
        bitbucket) grep -Eq 'returned error: 429([^0-9]|$)|HTTP 429' "$1" ;;
    esac
}
# --quota-file Q: the host's own rate-limit headers, from the responses `triggers` reads anyway
# (last one carrying them wins), as {vendor, window, measured, limit, remaining, reset, near_limit,
# calls}. window = seconds the limit spans (GitLab counts per minute); limit = the host's header,
# else the documented default for its window (null: none documented); remaining, reset and
# near_limit null when the host sent none; calls = requests this run sent that count against the
# quota (a GitHub 304 does not; a paginated call counts once). Header values are vendor data:
# only digits, and true/false for NearLimit, are kept.
QF=""
quota_note() {   # $1 = response(s) as printed with their headers: `gh api -i`, `glab api -i`, `-D` dumps
    [ -n "$QF" ] && [ -s "$1" ] || return 0
    tr -d '\r' < "$1" | awk -v out="$TMPD/quota.h" '
        /^HTTP\/[0-9.]+ [0-9]+/ { h = 1; next }
        h && /^$/ { h = 0; next }
        h { i = index($0, ":"); if (!i) next
            k = tolower(substr($0, 1, i - 1)); v = substr($0, i + 1); gsub(/^[ \t]+|[ \t]+$/, "", v)
            sub(/^x-/, "", k)
            if (k ~ /^ratelimit-(limit|remaining|reset)$/ && v ~ /^[0-9]+$/ && length(v) <= 12) q[substr(k, 11)] = v
            else if (k == "ratelimit-nearlimit" && (v == "true" || v == "false")) q["near"] = v }
        END { for (k in q) print k "=" q[k] > out }'
}
api_call() { [ -z "$QF" ] || printf '%s\n' "${1:-1}" >> "$TMPD/quota.calls"; }
quota_write() {
    [ -n "$QF" ] || return 0
    case "$V" in github) win=3600 fallback=5000 ;; gitlab) win=60 fallback=null ;; *) win=3600 fallback=1000 ;; esac
    qh() { sed -n "s/^$1=//p" "$TMPD/quota.h" 2>/dev/null | head -n 1; }
    n=$(awk '{ s += $1 } END { print s + 0 }' "$TMPD/quota.calls" 2>/dev/null || echo 0)
    jq -n -c --arg v "$V" --arg l "$(qh limit)" --arg r "$(qh remaining)" --arg t "$(qh reset)" --arg near "$(qh near)" \
        --argjson win "$win" --argjson fallback "$fallback" --argjson calls "${n:-0}" '
        {vendor: $v, window: $win, measured: ($l != "" or $r != ""),
         limit: (if $l != "" then ($l | tonumber) else $fallback end),
         remaining: (if $r != "" then ($r | tonumber) else null end),
         reset: (if $t != "" and ($t | tonumber) >= 1000000000 then ($t | tonumber | todate) else null end),
         near_limit: (if $near == "" then null else $near == "true" end), calls: $calls}' > "$QF.$$" && mv "$QF.$$" "$QF"
}
limited() { quota_write; die 9 "rate limited"; }
# rl <command…>: a rate limit exits 9 so the watcher backs off; other failures pass through.
rl() {
    rc=0; "$@" 2> "$TMPD/rl.err" || rc=$?
    [ "$rc" = 0 ] || ! rate_limited "$TMPD/rl.err" || limited
    cat "$TMPD/rl.err" >&2
    return "$rc"
}
# GitHub GET, conditional when --cache-dir is set: a 304 costs no quota (an authorized request) and
# hands back the body cached with its ETag. A page with a next link is fetched whole, uncached.
# $1 = API path, stdout = the body.
gh_get() {
    [ -n "$CACHE" ] || { api_call; rl gh api --paginate "$1"; return; }
    c="$CACHE/$(printf '%s' "$1" | cksum | cut -d' ' -f1)"
    # the ETag is vendor data: only its RFC 7232 shape reaches argv
    et=""; [ ! -s "$c.body" ] || et=$(grep -Ex '(W/)?"[!#-~]*"' "$c.etag" 2>/dev/null || true)
    rc=0
    if [ -n "$et" ]; then gh api -i -H "If-None-Match: $et" "$1" > "$TMPD/gh.resp" 2> "$TMPD/rl.err" || rc=$?
    else gh api -i "$1" > "$TMPD/gh.resp" 2> "$TMPD/rl.err" || rc=$?; fi
    quota_note "$TMPD/gh.resp"
    if [ "$(head -n 1 "$TMPD/gh.resp" | cut -d' ' -f2)" = 304 ]; then cat "$c.body"; return 0; fi
    api_call
    if [ "$rc" != 0 ]; then
        cat "$TMPD/gh.resp" >> "$TMPD/rl.err"   # -i prints the X-RateLimit headers on stdout
        ! rate_limited "$TMPD/rl.err" || limited
        cat "$TMPD/rl.err" >&2
        return "$rc"
    fi
    tr -d '\r' < "$TMPD/gh.resp" | awk 'h { print; next } /^$/ { h = 1 }' > "$TMPD/gh.body"
    tr -d '\r' < "$TMPD/gh.resp" | awk '/^$/ { exit } { print }' > "$TMPD/gh.head"
    if grep -Eiq '^link:.*rel="next"' "$TMPD/gh.head"; then
        rm -f "$c.body" "$c.etag"
        api_call; rl gh api --paginate "$1"; return
    fi
    # Two waits on one repo share the cache: each file renamed into place, the body before its ETag.
    cp "$TMPD/gh.body" "$c.body.$$" && mv "$c.body.$$" "$c.body"
    sed -n 's/^[Ee][Tt][Aa][Gg]: *//p' "$TMPD/gh.head" | head -n 1 > "$c.etag.$$" && mv "$c.etag.$$" "$c.etag"
    cat "$TMPD/gh.body"
}
# GitLab GET of every page, with the headers `glab api -i` prints before each page's body (status
# line, headers, blank line). $1 = API path, stdout = the bodies.
gl_get() {
    rc=0; glab api -i --paginate "$1" > "$TMPD/gl.resp" 2> "$TMPD/rl.err" || rc=$?
    n=$(grep -c '^HTTP/' "$TMPD/gl.resp" || true); [ "$n" -ge 1 ] || n=1   # one per page
    quota_note "$TMPD/gl.resp"; api_call "$n"
    [ "$rc" = 0 ] || ! rate_limited "$TMPD/rl.err" || limited
    cat "$TMPD/rl.err" >&2
    [ "$rc" = 0 ] || return "$rc"
    tr -d '\r' < "$TMPD/gl.resp" | awk '/^HTTP\/[0-9.]+ [0-9]+/ { h = 1; next } h && /^$/ { h = 0; next } !h'
}
# A GitHub PR's reviews, fetched once per run by whichever check needs them first (the fix role's
# findings, the answered check). $1 = PR number, stdout = the body.
gh_reviews() {
    [ -f "$TMPD/rv.$1" ] || gh_get "repos/$OWNER/$REPO/pulls/$1/reviews?per_page=100" > "$TMPD/rv.$1" \
        || { rm -f "$TMPD/rv.$1"; return 1; }
    cat "$TMPD/rv.$1"
}
GH_TOP='.[] | select(.issue_url | test("/issues/[0-9]+$")) | {pr: (.issue_url | split("/") | last | tonumber), comment_id: (.id | tostring), kind: "top", thread_id: null, user: .user.login, created_at, body: (.body // ""), authorized: "UNKNOWN", uid: .user.login, in_reply_to: null, review_id: null}'
GH_LINE='.[] | {pr: (.pull_request_url | split("/") | last | tonumber), comment_id: (.id | tostring), kind: "line", thread_id: (.in_reply_to_id // null | if . then tostring else . end), user: .user.login, created_at, body: (.body // ""), authorized: "UNKNOWN", uid: .user.login, in_reply_to: (.in_reply_to_id // null | if . then tostring else . end), review_id: (.pull_request_review_id // null | if . then tostring else . end)}'
# Open PRs -> $TMPD/tr.prs ({pr, url, title, author, head_branch, updated_at} lines); their comments -> stdout as
# {pr, comment_id, kind, thread_id, user, created_at, body, authorized, uid, in_reply_to, review_id}.
# $SINCE_Z only narrows the fetch: vendors filter on update time (a superset), and a new comment
# updates its PR.
trg_fetch() {
    case "$V" in
        github)
            gh_get "repos/$OWNER/$REPO/pulls?state=open&per_page=100" > "$TMPD/tr.page"
            jq -c '.[] | {pr: .number, url: .html_url, title: (.title // null), author: .user.login, head_branch: (.head.ref // null), updated_at}' "$TMPD/tr.page" > "$TMPD/tr.prs"
            # --backlog: each open PR's own comments, every age; else the repo's, narrowed by --since
            if [ -n "$BACKLOG" ]; then
                jq -r '.pr' "$TMPD/tr.prs" | while IFS= read -r n; do
                    check_ident '^[0-9]+$' "$n"
                    gh_get "repos/$OWNER/$REPO/issues/$n/comments?per_page=100" > "$TMPD/tr.page"
                    jq -c "$GH_TOP" "$TMPD/tr.page"
                    gh_get "repos/$OWNER/$REPO/pulls/$n/comments?per_page=100" > "$TMPD/tr.page"
                    jq -c "$GH_LINE" "$TMPD/tr.page"
                done
                return
            fi
            q="per_page=100"; [ -z "$SINCE_Z" ] || q="$q&since=$SINCE_Z"
            gh_get "repos/$OWNER/$REPO/issues/comments?$q" > "$TMPD/tr.page"
            jq -c "$GH_TOP" "$TMPD/tr.page"
            gh_get "repos/$OWNER/$REPO/pulls/comments?$q" > "$TMPD/tr.page"
            jq -c "$GH_LINE" "$TMPD/tr.page" ;;
        gitlab)
            q="state=opened&per_page=100"; [ -z "$SINCE_Z" ] || q="$q&updated_after=$SINCE_Z"
            gl_get "projects/$GL_PROJ/merge_requests?$q" > "$TMPD/tr.page"
            jq -c '.[] | {pr: .iid, url: .web_url, title: (.title // null), author: .author.username, head_branch: (.source_branch // null), updated_at}' "$TMPD/tr.page" > "$TMPD/tr.prs"
            jq -r '.pr' "$TMPD/tr.prs" | while IFS= read -r iid; do
                check_ident '^[0-9]+$' "$iid"
                # discussions, not notes: each note needs its discussion id to be replied to
                gl_get "projects/$GL_PROJ/merge_requests/$iid/discussions?per_page=100" > "$TMPD/tr.page"
                jq -c --argjson pr "$iid" '.[] | .id as $tid | (.notes[0].id // null) as $first | .notes[]? | select(.system != true) | {pr: $pr, comment_id: (.id | tostring), kind: (if .type == "DiffNote" or .position != null then "line" else "top" end), thread_id: $tid, user: .author.username, created_at, body: (.body // ""), authorized: "UNKNOWN", uid: .author.id, in_reply_to: (if .id == $first then null else ($first | tostring) end), review_id: null}' "$TMPD/tr.page"
            done ;;
        bitbucket)
            # BBQL: `updated_on > <instant>`, URL-encoded; the offset form, not Z
            q=""; [ -z "$SINCE_Z" ] || q="&q=updated_on%20%3E%20$(printf '%s' "${SINCE_Z%Z}" | sed 's/:/%3A/g')%2B00%3A00"
            rl bb_paged "$BB_API/pullrequests?state=OPEN&pagelen=50&fields=next,values.id,values.links.html.href,values.title,values.author.nickname,values.source.branch.name,values.updated_on$q" \
                '.values[] | {pr: .id, url: .links.html.href, title: (.title // null), author: .author.nickname, head_branch: (.source.branch.name // null), updated_at: .updated_on} | @json' > "$TMPD/tr.prs"
            jq -r '.pr' "$TMPD/tr.prs" | while IFS= read -r id; do
                check_ident '^[0-9]+$' "$id"
                rl bb_paged "$BB_API/pullrequests/$id/comments?pagelen=100&fields=next,values.id,values.content.raw,values.user.nickname,values.created_on,values.inline,values.deleted,values.parent.id" \
                    ".values[] | select(.deleted != true) | {pr: $id, comment_id: (.id | tostring), kind: (if .inline != null then \"line\" else \"top\" end), thread_id: null, user: .user.nickname, created_at: .created_on, body: (.content.raw // \"\"), authorized: \"UNKNOWN\", uid: null, in_reply_to: (.parent.id // null | if . then tostring else . end), review_id: null} | @json"
            done ;;
    esac
}
# --findings-file: one row per review this plugin posted after --since on a fix-role PR (author
# --fix-author, or listed in --fix-prs): {pr, url, title, head_branch, review_id, comment_id, thread_id, kind, user,
# created_at, counts}; counts = unreplied findings per severity emoji. GitHub keeps FILE findings
# in a review body: `pulls/N/reviews`, only for those PRs updated since.
# marked("finding"|"reply"): the body carries that marker in either form (a long-lived PR spans both).
JQ_MARKED='def marked($k): test("bot-" + $k + "(\\s*-->|\\]:\\s*#)");'
# An overview body this plugin posted: the review marker post/publish stamp, or, lacking it, the
# opening the review template fixes in every language (its heading, or the LGTM line).
JQ_OVERVIEW='def our_overview: marked("review") or test("\\A\\s*(### 🤖【AI REVIEW】Overview|\\*\\*LGTM 🌟\\*\\*)");'
JQ_FINDINGS='def sev_of: [splits("\n") | sub("^[\\s>*_-]+"; "") | select(startswith("#") | not)
        | (if startswith("🔴") then "🔴" elif startswith("🟠") then "🟠" elif startswith("🔵") then "🔵"
           elif startswith("📝") then "📝" else empty end)][0] // empty;
    def counts: [splits("bot-finding(\\s*-->|\\]:\\s*#)")] | .[:-1] | map(sev_of)
        | reduce .[] as $e ({}; .[$e] += 1);
    def summed: map(to_entries[]) | group_by(.key) | map({key: .[0].key, value: (map(.value) | add)}) | from_entries;
    # bodies -> their findings per severity, keyed by the heading a review gives it, in severity order ({} = LGTM)
    def labelled: (map(counts) | summed) as $c
        | reduce (["🔴", "MUST FIX"], ["🟠", "SHOULD FIX"], ["🔵", "SUGGESTION"], ["📝", "NOTE"]) as [$e, $l]
            ({}; if $c[$e] then .["\($e) \($l)"] = $c[$e] else . end);'
trg_findings() {
    jq -c --arg a "$FIX_AUTHOR" --arg l ",$FIX_PRS," '
        (.pr | tostring) as $n
        | select(($a != "" and ((.author // "") | ascii_downcase) == ($a | ascii_downcase))
                 or ($l | contains("," + $n + ",")))' "$TMPD/tr.prs" > "$TMPD/fx.prs"
    : > "$TMPD/fx.reviews"
    if [ "$V" = github ]; then
        jq -r --arg s "$SINCE_Z" 'select($s == "" or .updated_at > $s) | .pr' "$TMPD/fx.prs" | while IFS= read -r n; do
            check_ident '^[0-9]+$' "$n"
            gh_reviews "$n" > "$TMPD/fx.page"
            jq -c --argjson pr "$n" '.[] | select(.state != "PENDING")
                | {pr: $pr, comment_id: (.id | tostring), kind: "review", thread_id: null, user: .user.login,
                   created_at: .submitted_at, body: (.body // ""), in_reply_to: null, review_id: (.id | tostring)}' "$TMPD/fx.page"
        done > "$TMPD/fx.reviews"
    fi
    cat "$TMPD/tr.all" "$TMPD/fx.reviews" | jq -c -s --slurpfile prs "$TMPD/fx.prs" --arg since "$SINCE" \
        "$JQ_EPOCH$JQ_MARKED$JQ_FINDINGS"'
        ($prs | map({key: (.pr | tostring), value: .}) | from_entries) as $fix
        | ($since | if . == "" then null else epoch end) as $after
        | . as $all
        # a review left as a draft and published later: its line comments keep their creation time
        | [.[] | select(.kind == "review" and .created_at != null and ($after == null or (.created_at | epoch) > $after))
           | .review_id] as $published
        | [.[] | select($fix[.pr | tostring] != null and (.body | marked("finding"))
                         and .created_at != null
                         and ($after == null or (.created_at | epoch) > $after
                              or (.review_id as $r | $r != null and ($published | index([$r]) != null)))) | . as $f
           | select(.kind == "review"
                    or ([$all[] | select(.comment_id != $f.comment_id and (.body | marked("reply"))
                                         and ((.in_reply_to != null and .in_reply_to == $f.comment_id)
                                              or ($f.thread_id != null and .thread_id == $f.thread_id)))] | length) == 0)
           | . + {counts: (.body | counts), url: $fix[.pr | tostring].url, title: $fix[.pr | tostring].title, head_branch: $fix[.pr | tostring].head_branch}]
        # GitLab and Bitbucket have no review object: the findings of a PR fetched together are one review
        | group_by([.pr, (.review_id // "")])
        | map(sort_by(.comment_id | tonumber) | .[0] as $h
              | {pr: $h.pr, url: $h.url, title: $h.title, head_branch: $h.head_branch, review_id: ($h.review_id // ("c" + $h.comment_id)),
                 comment_id: $h.comment_id, thread_id: $h.thread_id, kind: $h.kind, user: $h.user,
                 created_at: (map(.created_at) | max),
                 counts: (map(.counts) | summed)}
              | select(.counts != {}))
        | .[]' > "$FINDINGS"
}
cmd_triggers() {
    parse_args "$@"
    vendor_init; SINCE=$(arg since); MARK=$(arg mark_file); BACKLOG=$(arg backlog)
    [ -z "$BACKLOG" ] || [ -z "$SINCE" ] || die 1 "open-pr.sh triggers: --backlog reads every age; it takes no --since"
    CACHE=""; [ "$V" != github ] || CACHE=$(arg cache_dir)
    [ -z "$CACHE" ] || mkdir -p "$CACHE"
    QF=$(arg quota_file)
    FINDINGS=$(arg findings_file); FIX_AUTHOR=$(arg fix_author); FIX_PRS=$(arg fix_prs)
    [ -z "$FIX_AUTHOR" ] || check_ident '^[A-Za-z0-9][A-Za-z0-9_.-]*$' "$FIX_AUTHOR"
    [ -z "$FIX_PRS" ] || check_ident '^[0-9]+(,[0-9]+)*$' "$FIX_PRS"
    TOKEN=$(arg token); [ -n "$TOKEN" ] || TOKEN=/open-pr
    printf '%s' "$TOKEN" | grep -Eq "$TOKEN_RE" \
        || die 1 "open-pr.sh triggers: --token must be /word (lowercase, digits, dashes) or @login: $TOKEN"
    SINCE_Z=""
    if [ -n "$SINCE" ]; then
        SINCE_Z=$(jq -rn --arg s "$SINCE" "$JQ_EPOCH"' $s | epoch | floor | todate' 2>/dev/null) && [ -n "$SINCE_Z" ] \
            || die 1 "open-pr.sh triggers: --since must be ISO-8601 (e.g. 2026-01-31T09:00:00Z): $SINCE"
    fi
    mf=$(cmd_marker --vendor "$V" --kind finding); mr=$(cmd_marker --vendor "$V" --kind reply)
    trg_fetch > "$TMPD/tr.all"
    [ -z "$FINDINGS" ] || trg_findings
    # --mark-file covers EVERY comment fetched, trigger or not, so a quiet repo's cursor moves.
    [ -z "$MARK" ] || jq -r -s "$JQ_EPOCH"' map(.created_at | epoch) | max // empty | floor | todate' \
        "$TMPD/tr.all" > "$MARK"
    # Marker-carrying (plugin-authored) comments are excluded, so a posted review never triggers
    # the next. The watcher's own account may ask: one person can be developer and reviewer.
    # An @login token matches case-insensitively, as logins do.
    # Answered, so dropped:
    # - a trigger a claim marker names (by anyone — the claim is the cross-machine lock), or one
    #   older than the newest claimed trigger on its PR (that claim answered the PR as it stood);
    # - one older than a review this plugin published on its PR, by a watcher or a manual run.
    #   Plugin review: GitHub, a submitted review whose body is our_overview or carries a finding
    #   marker, or whose line comments carry one (review_id) — never an issue comment; GitLab and
    #   Bitbucket, any note/comment carrying a finding marker, or a top-level one, not a reply, that
    #   is our_overview. A finding marker counts whoever posted it, as a claim marker does.
    #   Strictly after: GitHub stamps whole seconds, so a same-second review is unordered against the
    #   trigger — asking again beats dropping a request.
    trg_pending() {
        jq -c -s --slurpfile prs "$TMPD/tr.prs" --slurpfile rev "$TMPD/tr.reviews" --arg since "$SINCE" \
            --arg mf "$mf" --arg mr "$mr" --arg tok "$TOKEN" --arg v "$V" "$JQ_EPOCH$JQ_CLAIMS$JQ_MARKED$JQ_OVERVIEW"'
        ($prs | map({key: (.pr | tostring), value: .}) | from_entries) as $open
        | ([.[].body | claims[]] | unique) as $claimed
        | (map(select(.comment_id as $c | $claimed | index([$c]))) | group_by(.pr)
           | map({key: (.[0].pr | tostring), value: (map(.created_at | epoch) | max)}) | from_entries) as $last
        | ([.[] | select(.review_id != null and (.body | marked("finding"))) | .review_id] | unique) as $rids
        | ([.[] | select($v != "github" and ((.body | marked("finding"))
                                             or (.kind == "top" and .in_reply_to == null and (.body | our_overview))))]
           + [$rev[] | select((.body | marked("finding")) or (.body | our_overview)
                              or (.review_id as $r | $rids | index([$r])))]
           | group_by(.pr) | map({key: (.[0].pr | tostring), value: (map(.created_at | epoch) | max)})
           | from_entries) as $reviewed
        | ($since | if . == "" then null else epoch end) as $after
        | ("\\A\\s*" + ($tok | gsub("(?<c>[^A-Za-z0-9_])"; "\\\(.c)")) + "(\\s|\\z)") as $re
        | (if ($tok | startswith("@")) then "i" else "" end) as $fl
        | [ .[] | select($open[.pr | tostring] != null)
            | select(.body | test($re; $fl))
            | select((.body | contains($mf)) or (.body | contains($mr)) or (.body | contains("bot-claim:")) or (.body | contains("bot-report:")) | not)
            | select(.comment_id as $c | $claimed | index([$c]) | not)
            | select(($last[.pr | tostring] // null) as $l | $l == null or (.created_at | epoch) > $l)
            | select(($reviewed[.pr | tostring] // null) as $r | $r == null or (.created_at | epoch) >= $r)
            | select($after == null or (.created_at | epoch) > $after)
            | . + {url: $open[.pr | tostring].url, title: $open[.pr | tostring].title, pr_author: $open[.pr | tostring].author} ]
        | sort_by(.created_at | epoch) | .[]' "$TMPD/tr.all"
    }
    : > "$TMPD/tr.reviews"
    trg_pending > "$TMPD/tr.cand"
    # GitHub keeps a review apart from its comments: `pulls/N/reviews`, only for a PR that still has
    # a pending trigger, so a poll spends no call on a PR nobody asked about. A draft (PENDING) has
    # no submitted_at and is no answer.
    if [ "$V" = github ] && [ -s "$TMPD/tr.cand" ]; then
        jq -r '.pr' "$TMPD/tr.cand" | sort -u | while IFS= read -r n; do
            check_ident '^[0-9]+$' "$n"
            gh_reviews "$n" > "$TMPD/tr.page"
            jq -c --argjson pr "$n" '.[] | select(.state != "PENDING" and .submitted_at != null)
                | {pr: $pr, review_id: (.id | tostring), created_at: .submitted_at, body: (.body // "")}' "$TMPD/tr.page"
        done > "$TMPD/tr.reviews"
        trg_pending > "$TMPD/tr.cand"
    fi
    printf '{}\n' > "$TMPD/tr.auth"
    case "$V" in
    # Only comments that already match the trigger get a lookup, once per distinct author.
    # Bitbucket has none: trg_fetch set UNKNOWN.
    bitbucket) ;;
    github)
        # write access = permission admin or write: GitHub folds maintain into write and a custom
        # role into its base role, where role_name would be the custom name. 404 = no such user. A
        # login outside GitHub's shape (an app's `name[bot]`) is no. Any other failure stops the run so no
        # trigger is misjudged. Through gh_get: with --cache-dir an unchanged answer is a 304.
        jq -r '.uid // empty' "$TMPD/tr.cand" | sort -u | while IFS= read -r login; do
            if ! printf '%s' "$login" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9-]*$'; then a=no
            elif gh_get "repos/$OWNER/$REPO/collaborators/$login/permission" > "$TMPD/gh.perm" 2> "$TMPD/gh.perm.err"; then
                a=$(jq -r 'if type == "object" and (.permission as $r | ["admin", "write"] | index([$r]))
                           then "yes" else "no" end' "$TMPD/gh.perm" 2>/dev/null) || a=no
                [ -n "$a" ] || a=no
            elif grep -q '404' "$TMPD/gh.perm.err"; then
                a=no
            else
                cat "$TMPD/gh.perm.err" >&2
                die 1 "open-pr.sh triggers: could not read the repository permission of GitHub user $login"
            fi
            jq -nc --arg u "$login" --arg a "$a" '{($u): $a}'
        done > "$TMPD/tr.auth.l"
        jq -s 'add // {}' "$TMPD/tr.auth.l" > "$TMPD/tr.auth" ;;
    gitlab)
        # write access = Developer (30) or above; 404 = not a member. Any other failure stops
        # the run so no trigger is misjudged.
        jq -r '.uid // empty' "$TMPD/tr.cand" | sort -u | while IFS= read -r uid; do
            check_ident '^[0-9]+$' "$uid"
            api_call
            if glab api "projects/$GL_PROJ/members/all/$uid" > "$TMPD/gl.member" 2> "$TMPD/gl.member.err"; then
                a=$(jq -r 'if (.access_level // 0) >= 30 then "yes" else "no" end' "$TMPD/gl.member")
            elif rate_limited "$TMPD/gl.member.err"; then
                limited
            elif grep -q '404' "$TMPD/gl.member.err"; then
                a=no
            else
                cat "$TMPD/gl.member.err" >&2
                die 1 "open-pr.sh triggers: could not read the membership of GitLab user $uid"
            fi
            jq -nc --arg u "$uid" --arg a "$a" '{($u): $a}'
        done > "$TMPD/tr.auth.l"
        jq -s 'add // {}' "$TMPD/tr.auth.l" > "$TMPD/tr.auth" ;;
    esac
    quota_write
    # --backlog: one request per PR, its newest trigger by someone allowed; `superseded` = the
    # older ones it answers for.
    jq -c -s --slurpfile a "$TMPD/tr.auth" --arg bl "$BACKLOG" "$JQ_EPOCH"'
        map((if .uid != null then ($a[0][.uid | tostring] // "no") else .authorized end) as $auth
            | {pr, url, title, pr_author, comment_id, kind, thread_id, user, created_at, body, authorized: $auth})
        | if $bl == "" then .[] else
              map(select(.authorized != "no")) | group_by(.pr)
              | map(sort_by(.created_at | epoch) | .[-1] + {backlog: true, superseded: [.[:-1][].comment_id]})
              | sort_by(.created_at | epoch) | .[]
          end' "$TMPD/tr.cand"
}

# One open PR/MR number per line, every page: the watcher drops the rows of merged/closed ones.
cmd_open_prs() {
    parse_args "$@"; vendor_init
    case "$V" in
        github)    rl gh api --paginate "repos/$OWNER/$REPO/pulls?state=open&per_page=100" --jq '.[].number' ;;
        gitlab)    rl glab api --paginate "projects/$GL_PROJ/merge_requests?state=opened&per_page=100" > "$TMPD/op.page"
                   jq -r '.[].iid' "$TMPD/op.page" ;;
        bitbucket) rl bb_paged "$BB_API/pullrequests?state=OPEN&pagelen=50&fields=next,values.id" '.values[].id' ;;
    esac
}

# web_link <sha> [<from sha> [<text>]]: the markdown link to one commit, or with a from SHA to the
# vendor's compare view of from...sha (three dots: the changes since their merge base), its text
# `from...sha` short unless <text> names it. GitLab's host is the instance's own, so it is never
# defaulted.
web_link() {
    case "$V" in
        github)    W_BASE="https://$(arg host | grep . || printf 'github.com')/$OWNER/$REPO" ;;
        gitlab)    H=$(req host); W_BASE="https://$H/$OWNER/$REPO/-" ;;
        bitbucket) W_BASE="https://$(arg host | grep . || printf 'bitbucket.org')/$OWNER/$REPO" ;;
        *) die 1 "open-pr.sh: unknown vendor: $V" ;;
    esac
    if [ -z "${2:-}" ]; then
        case "$V" in
            bitbucket) printf '[%.7s](%s/commits/%s)\n' "$1" "$W_BASE" "$1" ;;
            *)         printf '[%.7s](%s/commit/%s)\n' "$1" "$W_BASE" "$1" ;;
        esac
        return
    fi
    text=${3:-$(printf '%.7s...%.7s' "$2" "$1")}
    # Bitbucket names the source (the newer side) first, separated by an encoded CR
    case "$V" in
        bitbucket) printf '[%s](%s/branches/compare/%s%%0D%s#diff)\n' "$text" "$W_BASE" "$1" "$2" ;;
        *)         printf '[%s](%s/compare/%s...%s)\n' "$text" "$W_BASE" "$2" "$1" ;;
    esac
}

cmd_commit_url() {
    parse_args "$@"
    V=$(req vendor); OWNER=$(req owner); REPO=$(req repo); SHA=$(req sha)
    check_ident '^[0-9a-fA-F]+$' "$SHA"
    web_link "$SHA"
}

# review-range: what this review covers. Every review reads the whole PR, so `whole=` links the
# PR's changes up to the head B (compare merge-base...B, its text B); a re-review adds `new=`, the
# commits since the newest earlier review this account posted with this plugin, A...B. That A is only kept while the
# worktree knows it as an ancestor of B and it differs from B — a force-push since, or nothing new,
# leaves `new=` empty. GitHub records each review's commit; elsewhere the overview's own anchor link
# carries it (its compare form's right side, or a plain commit link).
# Only the running account's own overviews count: a developer's self-review with this plugin is not
# the review this one follows. An account the vendor cannot name (UNKNOWN) ⇒ no previous review;
# Bitbucket compares account ids, its nicknames are not unique. The newest own overview decides:
# one whose anchor is gone prints an empty line, so no older overview stands in for it.
prev_reviewed() {
    me=$(ctx_account 2>/dev/null || true)
    case "$me" in ""|UNKNOWN|null) return 0 ;; esac
    if [ "$V" = bitbucket ]; then
        me=$(bb_curl "https://api.bitbucket.org/2.0/user?fields=account_id" | jq -r '.account_id // empty' | tr -cd 'A-Za-z0-9:_-')
        [ -n "$me" ] || return 0
    fi
    case "$V" in
        github) gh api --paginate "repos/$OWNER/$REPO/pulls/$N/reviews" \
                    | jq -r --arg me "$me" "$JQ_MARKED$JQ_OVERVIEW"'.[] | select(.state != "PENDING" and .user.login == $me and (.body // "" | our_overview)) | .commit_id' ;;
        gitlab) gl_discussions_cached "$N" \
                    | jq -r --arg me "$me" "$JQ_MARKED$JQ_OVERVIEW$JQ_ANCHOR_SHA"'.[] | .notes[0] | select(.position == null and .system != true and .author.username == $me and (.body // "" | our_overview)) | .body | (anchor_sha // "")' ;;
        bitbucket) bb_paged "$BB_API/pullrequests/$N/comments?pagelen=100&fields=next,values.content.raw,values.user.account_id,values.inline,values.parent.id,values.deleted" \
                    "$JQ_MARKED$JQ_OVERVIEW$JQ_ANCHOR_SHA"'.values[] | select(.deleted != true and .inline == null and .parent == null and .user.account_id == "'"$me"'") | .content.raw // "" | select(our_overview) | (anchor_sha // "")' ;;
    esac | tail -n 1
}
# The SHA an overview's anchor names — its first commit or compare link: B of a compare link
# (from...B; Bitbucket's B%0DA), else the commit's own SHA.
JQ_ANCHOR_SHA='def anchor_sha: (first(match("/compare/[0-9a-f]{7,40}\\.\\.\\.([0-9a-f]{7,40})|/branches/compare/([0-9a-f]{7,40})%0d|/commits?/([0-9a-f]{7,40})"; "gi")) | [.captures[] | select(.string != null)][0].string) // empty;'
cmd_review_range() {
    parse_args "$@"
    post_init
    W=$(req worktree); BASE=$(req base); B=$(req head_sha)
    check_ident '^[0-9a-fA-F]+$' "$B"
    B=$(git -C "$W" rev-parse --verify --quiet "$B^{commit}") || die 1 "open-pr.sh review-range: $W does not hold the head commit"
    MB=$(git -C "$W" merge-base "origin/$BASE" "$B" 2>/dev/null || true)
    [ "$MB" != "$B" ] || MB=""
    A=$(prev_reviewed || true)
    if [ -n "$A" ]; then
        A=$(git -C "$W" rev-parse --verify --quiet "$A^{commit}" 2>/dev/null || true)
        [ -n "$A" ] && [ "$A" != "$B" ] && git -C "$W" merge-base --is-ancestor "$A" "$B" 2>/dev/null || A=""
    fi
    WHOLE=$(web_link "$B" "$MB" "$(printf '%.7s' "$B")") || exit 1
    NEW=""; [ -z "$A" ] || NEW=$(web_link "$B" "$A") || exit 1
    printf 'to=%s\nbase=%s\nsince=%s\nwhole=%s\nnew=%s\n' "$B" "$MB" "$A" "$WHOLE" "$NEW"
}
cmd_marker() {
    parse_args "$@"
    V=$(req vendor); K=$(req kind)
    # claim markers name the trigger comment they lock: bot-claim:<comment id>
    # a report marker names the trigger whose review result it carries: bot-report:<comment id>
    case "$K" in claim|report) C=$(req comment_id); check_ident '^[0-9]+$' "$C"; K="$K:$C" ;; esac
    case "$K" in
        finding|reply|claim:*|report:*) marker_text "$K" ;;
        *) die 1 "open-pr.sh marker: --kind finding|reply|claim|report (claim and report take --comment-id)" ;;
    esac
}
# The marker literal of kind $1 in vendor $V's form: an HTML comment, or on Bitbucket (which escapes
# raw HTML) a link reference definition. `review` is stamped by post/publish on every overview, so a
# review of any shape (an LGTM line included) is known as this plugin's; prompts never write it.
marker_text() {
    case "$V" in
        github|gitlab) printf '<!-- bot-%s -->\n' "$1" ;;
        bitbucket) printf '[bot-%s]: #\n' "$1" ;;
        *) die 1 "open-pr.sh marker: --vendor github|gitlab|bitbucket" ;;
    esac
}

# ------------------------------------------------------------ data-dir ----
# Never inside a reviewed repo, so no repo has to .gitignore it. Config: `data_dir` (default)
# plus `data_dirs` [{"root","dir"}]; the longest root at or above the repo wins, so separate
# workspaces keep separate memory.
data_conf() {
    [ -n "${XDG_CONFIG_HOME:-}${HOME:-}" ] || die 1 "open-pr: neither XDG_CONFIG_HOME nor HOME is set"
    printf '%s' "${XDG_CONFIG_HOME:-$HOME/.config}/open-pr/config.json"
}
# The config as JSON; absent or empty ⇒ {}. Anything else that is not a JSON
# object stops the run — read as "unset", a later --set would overwrite it.
conf_json() {
    f=$(data_conf)
    [ -s "$f" ] || { printf '{}'; return 0; }
    rc=0; jq -e -n 'input | type == "object"' "$f" >/dev/null 2>&1 || rc=$?
    # a jq killed by a signal read nothing: never tell the user to delete a config it never read; its
    # status passes on, so the caller sees a crash
    [ "$rc" -le 128 ] || die "$rc" "open-pr: jq exited $rc (killed by a signal) reading $f"
    [ "$rc" = 0 ] || die 1 "open-pr: $f is not a JSON object — fix it or delete it"
    cat "$f"
}
# `~` and a relative path → absolute (not yet resolved: the caller cd's into it).
expand_path() {
    case "$1" in
        "~"|"~/"*) printf '%s' "${HOME:?HOME is not set}${1#\~}" ;;
        /*|[A-Za-z]:[\\/]*) printf '%s' "$1" ;;
        *) printf '%s' "$PWD/$1" ;;
    esac
}
# data_dir [L]: `<data>` for location L (default the cwd), symlinks resolved.
data_dir() {
    loc=${1:-.}
    [ -d "$loc" ] || die 1 "open-pr: no such directory: $loc"
    loc=$(cd "$loc" && pwd -P)
    c=$(conf_json) || exit $?
    v=$(printf '%s' "$c" | jq -r --arg l "$loc" '. as $c
        | [(.data_dirs // [])[] | objects
           | select((.root | type) == "string" and .root != "" and (.dir | type) == "string" and .dir != "")
           | (.root | rtrimstr("/")) as $r
           | select($r == $l or ($l | startswith($r + "/")))
           | {n: ($r | length), dir}]
        | max_by(.n).dir // ($c.data_dir | strings | select(. != ""))')
    [ -n "$v" ] || die 7 "open-pr: data directory not set for $loc ($(data_conf) has no data_dirs root above it and no data_dir)"
    printf '%s' "$v"
}
# Write the config with jq filter $1 applied (--arg d = $2, --arg r = $3).
conf_write() {
    conf=$(conf_json); conf_f=$(data_conf)
    mkdir -p "$(dirname "$conf_f")"
    printf '%s' "$conf" | jq --arg d "$2" --arg r "${3:-}" "$1" > "$TMPD/config.json"
    mv "$TMPD/config.json" "$conf_f"
}
cmd_data_dir() {
    if [ "${1:-}" = --all ]; then
        [ $# -eq 1 ] || die 1 "open-pr.sh data-dir: --all takes no other option"
        c=$(conf_json) || exit $?
        all=$(printf '%s' "$c" | jq -r '[((.data_dirs // [])[] | objects | .dir), .data_dir]
            | map(select(type == "string" and . != ""))
            | reduce .[] as $d ([]; if index([$d]) then . else . + [$d] end) | .[]')
        [ -n "$all" ] || die 7 "open-pr: data directory not set ($(data_conf) has no data_dir or data_dirs)"
        printf '%s\n' "$all"
        return 0
    fi
    parse_args "$@"
    s=$(arg set); ar=$(arg add_root); ad=$(arg dir)
    [ -z "$ar$ad" ] || { [ -n "$ar" ] && [ -n "$ad" ] && [ -z "$s" ]; } \
        || die 1 "open-pr.sh data-dir: --add-root R and --dir P go together, without --set"
    if [ -n "$s" ]; then
        conf_json >/dev/null
        s=$(expand_path "$s"); mkdir -p "$s"; s=$(cd "$s" && pwd)
        conf_write '.data_dir = $d' "$s"
        printf '%s\n' "$s"
    elif [ -n "$ar" ]; then
        conf_json >/dev/null
        ar=$(expand_path "$ar")
        [ -d "$ar" ] || die 1 "open-pr: no such directory: $ar"
        ar=$(cd "$ar" && pwd -P)
        ad=$(expand_path "$ad"); mkdir -p "$ad"; ad=$(cd "$ad" && pwd)
        conf_write '.data_dirs = ([(.data_dirs // [])[] | select((objects | .root) != $r)] + [{root: $r, dir: $d}])' "$ad" "$ar"
        printf '%s\n' "$ad"
    else
        d=$(data_dir "$(arg repo_dir)")
        printf '%s\n' "$d"
    fi
}

# --------------------------------------------------------- find-memory ----
# Existing notebooks/review/ memory below the cwd, for the data-dir cases to
# offer as an import. No --repo: a suggested data directory (notebooks/review
# beside the repo, or at the cwd outside any repo) plus each notebooks/review/
# up to one repo deep. --repo R: each notebooks/review/R. Paths are absolute.
cmd_find_memory() {
    parse_args "$@"
    r=$(arg repo)
    if [ -n "$r" ]; then
        check_ident '^[A-Za-z0-9_.-]+$' "$r"
        pat="*/notebooks/review/$r"; depth=4
    else
        if top=$(git rev-parse --show-toplevel 2>/dev/null); then base=$(dirname "$top"); else base=$PWD; fi
        printf 'suggest=%s/notebooks/review\n' "$base"
        pat="*/notebooks/review"; depth=3
    fi
    find . -maxdepth "$depth" -type d -path "$pat" 2>/dev/null \
        | grep -Ev '/(node_modules|worktrees)/' \
        | while IFS= read -r d; do printf 'found=%s\n' "$PWD/${d#./}"; done
}

# ------------------------------------------------------------ settings ----
# What a comment must start with to call a watcher (watch.trigger, triggers --token).
TOKEN_RE='^(/[a-z][a-z0-9-]*|@[A-Za-z0-9][A-Za-z0-9_.-]*)$'
NL='
'
# settings_set <file> <key> <value>: the keys the menu bar changes, each value checked against
# reference/settings-schema.md; written via a temp file renamed into place, under the watcher's
# state lock. Refused (exit 4) ⇒ the file is untouched.
settings_set() {
    case "$2" in
        watch.max_concurrent|watch.poll_interval_seconds) re='^[1-9][0-9]{0,5}$'; as=argjson ;;
        watch.trigger) re=$TOKEN_RE; as=arg ;;
        watch.notify.review_started|watch.notify.question|watch.notify.draft_ready|watch.notify.posted|\
        watch.notify.re_review|watch.notify.findings|watch.notify.error|review.auto_submit_review|\
        review.post_lgtm|review.auto_resolve_fixed_findings|review.review_ci_status) re='^(true|false)$'; as=argjson ;;
        review.doctor_schedule) re='^([1-9][0-9]{0,3} (days|weeks|months)|never)$'; as=arg ;;
        *) die 4 "open-pr.sh settings: --set takes one of watch.max_concurrent, watch.poll_interval_seconds, watch.trigger, watch.notify.<event>, review.auto_submit_review, review.post_lgtm, review.auto_resolve_fixed_findings, review.review_ci_status, review.doctor_schedule — not: $2" ;;
    esac
    case "$3" in *"$NL"*) die 4 "open-pr.sh settings: invalid value for $2" ;; esac
    printf '%s' "$3" | grep -Eq "$re" || die 4 "open-pr.sh settings: invalid value for $2: $3"
    [ -s "$1" ] || die 1 "open-pr.sh settings: $1 does not exist yet — the first review or watch in that repo writes it"
    mkdir -p "$(dirname "$1")/watch"
    dir_lock "$(dirname "$1")/watch/.lock" 30 "open-pr.sh settings: $(dirname "$1")/watch/.lock still held after 30s"
    jq --argjson p "$(printf '%s' "$2" | jq -R 'split(".")')" "--$as" v "$3" \
        'if type == "object" then setpath($p; $v) else error("not a JSON object") end' "$1" > "$1.tmp.$$" \
        || { rm -f "$1.tmp.$$"; die 1 "open-pr.sh settings: $1 is not a JSON object — left as it is"; }
    mv "$1.tmp.$$" "$1"
    repo_unlock
}
# Prints the repo's settings.json with every read-time default applied, plus the computed
# doctor_due and doctor_next_at. `--set K --value V` writes one key first (settings_set).
# The star question at the end of a review/fix run. Asked only where gh can tell the answer is still
# "not starred": absent, logged out or offline ⇒ never asked, so nobody who starred is asked again.
# The answer lives in the user-level config, beside the data directory: once starred gh is never
# called again, and "Later" silences it for 30 days.
STAR_REPO=TOMOSIA-VIETNAM/open-pr
star_ask() {
    c=$(conf_json) || exit $?
    quiet=$(printf '%s' "$c" | jq -r '.star.state == "starred"
        or (([.star.later_at | strings | fromdateiso8601?] | .[0] // 0) + 2592000 > now)')
    [ "$quiet" = false ] || { printf 'false'; return 0; }
    command -v gh >/dev/null 2>&1 || { printf 'false'; return 0; }
    rc=0; gh api "user/starred/$STAR_REPO" > /dev/null 2> "$TMPD/star.err" || rc=$?
    if [ "$rc" = 0 ]; then
        conf_write '.star = {state: "starred"}' ""
        printf 'false'
    elif grep -q 'HTTP 404' "$TMPD/star.err"; then printf 'true'
    else printf 'false'
    fi
}
cmd_star() {
    parse_args "$@"
    if [ -n "$(arg add)" ]; then
        need gh
        gh api -X PUT "user/starred/$STAR_REPO" > /dev/null \
            || die 1 "url=https://github.com/$STAR_REPO"
        conf_write '.star = {state: "starred"}' ""
        printf 'starred\n'
    elif [ -n "$(arg later)" ]; then
        conf_write '.star = {state: "later", later_at: (now | todate)}' ""
        printf 'later\n'
    else
        die 1 "open-pr.sh star: --add or --later"
    fi
}
cmd_settings() {
    parse_args "$@"
    data=$(data_dir "$(arg repo_dir)")
    # memory_dir rides along: "never bootstrapped" and "memory kept somewhere
    # else" print byte-identical defaults otherwise.
    mem_dir="$data/$(req repo)"
    f="$mem_dir/settings.json"
    k=$(arg set)
    if [ -n "$k" ]; then v=$(req value); settings_set "$f" "$k" "$v"
    elif [ -n "$(arg value)" ]; then die 1 "open-pr.sh settings: --value needs --set"; fi
    if [ -s "$f" ]; then raw=$(cat "$f"); found=true; else raw='{}'; found=false; fi
    star=null; [ -z "$(arg star)" ] || star=$(star_ask)
    printf '%s' "$raw" | jq --arg memdir "$mem_dir" --argjson found "$found" --argjson star "$star" "$JQ_EPOCH"'
        # A boolean defaulting to true needs has(): the // operator treats an explicit
        # false as absent and would flip a stored false back to the default.
        def default_bool($node; $key; $fallback):
            if ($node // {}) | has($key) then $node[$key] else $fallback end;
        def dur_secs:
            capture("(?<n>[0-9]+) (?<u>day|week|month)s?") as $m
            | ($m.n | tonumber) * (if $m.u == "day" then 86400 elif $m.u == "week" then 604800 else 2592000 end);
        # doctored_at in UTC, its zone honoured; a bare date counts from its midnight UTC
        ([.review.doctored_at | strings | (epoch?, (.[0:10] + "T00:00:00Z" | fromdateiso8601?))] | .[0]) as $dep
        | (.review.doctor_schedule // "1 months") as $sched
        | (if (.review.doctored // false) != true or $sched == "never" or $dep == null then null
           else (try ($dep + ($sched | dur_secs) | floor | todate) catch null) end) as $next
        | {
            review: ((.review // {}) + {
                auto_submit_review: (.review.auto_submit_review // false),
                auto_resolve_fixed_findings: (.review.auto_resolve_fixed_findings // false),
                post_lgtm: default_bool(.review; "post_lgtm"; true),
                doctor_schedule: (.review.doctor_schedule // "1 months"),
                many_files_threshold: (.review.many_files_threshold // 30),
                big_file_threshold_kb: (.review.big_file_threshold_kb // 20),
                project_docs_found: (.review.project_docs_found // []),
                templates_copied: (.review.templates_copied // []),
                pr_template_paths: (.review.pr_template_paths // [])
            }),
            fix: ((.fix // {}) + {
                decline_needs_confirmation: default_bool(.fix; "decline_needs_confirmation"; true),
                auto_push: (.fix.auto_push // false)
            }),
            shared: (.shared // {}),
            watch: ((.watch // {}) + {
                max_concurrent: (.watch.max_concurrent // 5),
                poll_interval_seconds: (.watch.poll_interval_seconds // 180),
                trigger: (.watch.trigger // "/open-pr"),
                notify: ((.watch.notify // {}) + {
                    review_started: default_bool(.watch.notify; "review_started"; true),
                    question: default_bool(.watch.notify; "question"; true),
                    draft_ready: default_bool(.watch.notify; "draft_ready"; true),
                    posted: default_bool(.watch.notify; "posted"; true),
                    re_review: default_bool(.watch.notify; "re_review"; true),
                    findings: default_bool(.watch.notify; "findings"; true),
                    error: default_bool(.watch.notify; "error"; true)
                })
            }),
            watch_configured: has("watch"),
            schema_version: (.schema_version // null),
            memory_dir: $memdir,
            memory_found: $found,
            # when the schedule next makes it due: null when never run, unscheduled or unreadable
            doctor_next_at: $next,
            doctor_due: (
                if (.review.doctored // false) != true then true
                elif (.review.doctor_schedule // "1 months") == "never" then false
                elif $next == null then true
                else (now > ($next | fromdateiso8601))
                end
            )
        } + (if $star == null then {} else {star_ask: $star} end)'
}

# -------------------------------------------------------- risk-signals ----
# Whether a PR touches anything a security pass has to look at, read off the local diff merge-base..S
# in the worktree (the commit every review Step read). Cheap and deterministic on purpose: no signal
# ⇒ the review spends nothing on a security pass. A whole file counts by its path (dependency
# manifest, CI, infra, secret material, auth code); otherwise an ADDED line has to match a sink
# pattern. Tests, docs and lockfiles never signal: a vulnerability there is not shipped code.
# Client-side files (react, vue) only signal on what is a sink in a browser, shell scripts only on
# secrets — a command in a shell script is its normal work, not untrusted input reaching a shell.
risk_skip() {
    printf '%s' "$1" | grep -Eiq '(^|/)(tests?|specs?|__tests__|__mocks__|fixtures?|e2e|docs?)/|(^|/)test_[^/]*\.py$|[._-](test|spec)\.[a-z]+$|_(test|spec)\.[a-z]+$|Test\.(php|java|kt)$|\.(md|mdx|markdown|rst|adoc)$|(^|/)(package-lock\.json|yarn\.lock|pnpm-lock\.yaml|composer\.lock|Gemfile\.lock|poetry\.lock|Pipfile\.lock|Cargo\.lock|go\.sum|uv\.lock)$'
}
# The class a path signals on by itself, or nothing.
risk_path_class() {
    b=$(basename "$1")
    case "$b" in
        package.json|composer.json|Gemfile|requirements*.txt|pyproject.toml|Pipfile|setup.py|go.mod|Cargo.toml|pom.xml|build.gradle|build.gradle.kts|*.gemspec) printf deps; return ;;
        .gitlab-ci.yml|bitbucket-pipelines.yml|Jenkinsfile|.travis.yml) printf ci; return ;;
        Dockerfile|Dockerfile.*|*.dockerfile|docker-compose*.yml|docker-compose*.yaml|*.tf|*.tfvars|serverless.yml|template.yaml|sam.yaml|.htaccess|nginx*.conf) printf infra; return ;;
        .env|.env.*|*.pem|*.key|*.p12|*.pfx|id_rsa*|credentials*|secrets*) printf secrets; return ;;
    esac
    printf '%s' "$1" | grep -Eq '(^|/)(\.github/workflows|\.circleci)/' && { printf ci; return; }
    printf '%s' "$1" | grep -Eiq '(^|/)[^/]*(auth|login|logout|session|permission|polic(y|ies)|guard|acl|oauth|jwt|middleware|password|csrf)[^/]*$' && printf auth
}
cmd_risk_signals() {
    parse_args "$@"
    W=$(req worktree); BASE=$(req base); S=$(req head_sha)
    check_ident '^[0-9a-fA-F]+$' "$S"
    PATCH=$(arg patch); MAXB=""
    if [ -n "$PATCH" ]; then MAXB=$(req max_patch_bytes); check_ident '^[0-9]+$' "$MAXB"; fi
    S=$(git -C "$W" rev-parse --verify --quiet "$S^{commit}") || die 1 "open-pr.sh risk-signals: $W does not hold the head commit"
    MB=$(git -C "$W" merge-base "origin/$BASE" "$S" 2>/dev/null) || die 1 "open-pr.sh risk-signals: no merge base of $S with origin/$BASE"
    git -C "$W" -c core.quotePath=false diff --no-color --no-ext-diff --name-only "$MB" "$S" > "$TMPD/risk-files" || die 1 "open-pr.sh risk-signals: git diff failed"
    : > "$TMPD/risk-kinds"
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        if risk_skip "$p"; then kind=skip
        else
            case "$(base_stack "$p")" in react|vue) kind=client ;; shell) kind=shell ;; *) kind=server ;; esac
        fi
        printf '%s\t%s\t%s\n' "$p" "$kind" "$(risk_path_class "$p")" >> "$TMPD/risk-kinds"
    done < "$TMPD/risk-files"
    git -C "$W" -c core.quotePath=false diff --no-color --no-ext-diff -U0 "$MB" "$S" > "$TMPD/risk-diff" || die 1 "open-pr.sh risk-signals: git diff failed"
    # Patterns are matched on the lowercased added line; [(] and [.] keep them portable ERE.
    awk -v kinds="$TMPD/risk-kinds" -v q="'" '
        BEGIN {
            FS = "\n"
            while ((getline l < kinds) > 0) { split(l, f, "\t"); K[f[1]] = f[2]; PC[f[1]] = f[3]; order[++files] = f[1] }
            n = 0
            R["sql"]     = "(select|insert|update|delete)[^a-z].*[^a-z](from|into|set|where)[^a-z]|whereraw|db::raw|find_by_sql|raw[(]|execute[(]|executemany|createquery|createnativequery|[$]wpdb->|sequelize[.]query|[.]query[(]|(where|order|having|pluck|select|joins)[(] *[\"].*#[{]"
            R["exec"]    = "exec[(]|execsync|execfile|spawn[(]|child_process|subprocess|os[.]system|popen|shell_exec|passthru|proc_open|system[(]|runtime[.]getruntime|processbuilder|%x[{(]|open3"
            R["code"]    = "eval[(]|new function[(]|pickle[.]loads?|yaml[.]load[(]|unsafe_load|unserialize[(]|marshal[.]load|objectinputstream|instance_eval|class_eval|constantize|vm[.]run|__import__|(include|require)(_once)?[ (]+[$]|render +inline:"
            R["path"]    = "readfile|writefile|createreadstream|createwritestream|sendfile|send_file|send_from_directory|file_get_contents|file_put_contents|fopen[(]|move_uploaded_file|unlink[(]|rmtree|file[.](read|write|open)|path[.](join|resolve)[(]|os[.]path[.]join|multer|upload|extractall|zipfile|tarfile"
            R["url"]     = "requests[.](get|post|put|patch|delete|request)|urlopen|urllib|curl_exec|curl_init|net::http|httparty|faraday|guzzle|http::(get|post)|https?[.](get|request)[(]|axios|redirect_to|redirect[(]"
            R["html"]    = "innerhtml|outerhtml|insertadjacenthtml|dangerouslysetinnerhtml|v-html|[|] *safe|mark_safe|html_safe|<%==|<%= *raw[ (]|[{]!!|document[.]write|bypasssecuritytrust|render_template_string|markup[(]|autoescape|(echo|print) +[$]_(get|post|request|cookie)"
            R["crypto"]  = "md5|sha1|createcipher|math[.]random|random[.]random|mt_rand|[^a-z_]rand[(]|aes-[0-9]+-ecb|mode_ecb|verify *[=:] *false|rejectunauthorized|insecureskipverify|ssl_verify|jwt[.]decode"
            v = "[^\"" q " ]"; v = v v v v v v v v   # a literal of 8+ characters, without an ERE interval old awks lack
            R["secrets"] = "(password|passwd|secret|api_?key|private_?key|access_?token|client_secret|auth_?token)[a-z_]*[\"" q "]? *(=|:|=>) *[\"" q "]" v "|begin [a-z ]*private key"
            R["auth"]    = "authenticat|authoriz|permission|is_?admin|current_?user|before_action|login_required|preauthorize|middleware|gate::|->can[(]|session(\\[|[.])|[$]_session|setcookie|csrf|cors|access-control-allow"
            CLIENT = " html code secrets "; SHELL = " secrets "
        }
        function emit(c, p, ln) { if (!((c, p) in SEEN)) { SEEN[c, p] = 1; n++; if (n <= 40) printf "signal\t%s\t%s:%d\n", c, p, ln } }
        /^diff --git / { hdr = 1; next }
        # git ends a header path holding a space with a tab, which is no part of the name
        hdr && /^\+\+\+ / { p = substr($0, 5); sub(/^b\//, "", p); sub(/\t$/, "", p); if (p == "/dev/null") p = old; first = 1; next }
        hdr && /^--- / { old = substr($0, 5); sub(/^a\//, "", old); sub(/\t$/, "", old); next }
        hdr && !/^@@ / { next }
        /^@@ / {
            hdr = 0
            h = $0; sub(/^@@ -[0-9,]+ \+/, "", h); sub(/[, ].*/, "", h); ln = h + 0
            if (first) { first = 0; if (K[p] != "skip" && PC[p] != "") emit(PC[p], p, ln > 0 ? ln : 1) }   # a file with no hunk (binary) is caught in END
            next
        }
        /^\+/ {
            if (K[p] != "skip") {
                t = tolower(substr($0, 2))
                for (c in R) {
                    if (K[p] == "client" && index(CLIENT, " " c " ") == 0) continue
                    if (K[p] == "shell" && index(SHELL, " " c " ") == 0) continue
                    if (t ~ R[c]) emit(c, p, ln)
                }
            }
            ln++
        }
        END {
            for (i = 1; i <= files; i++) { f1 = order[i]; if (K[f1] != "skip" && PC[f1] != "") emit(PC[f1], f1, 1) }
            if (n > 40) printf "more=%d\n", n - 40
        }
    ' "$TMPD/risk-diff"
    [ -n "$PATCH" ] || return 0
    # The review's skipped-files record (`- <path> — <reason>` lines): a file it left unread stays
    # out of the patch too. Each path is compared as a whole line, never interpreted.
    : > "$TMPD/risk-unread"
    SKIPF=$(arg skip_list)
    if [ -n "$SKIPF" ] && [ -f "$SKIPF" ]; then
        awk 'substr($0, 1, 2) == "- " { i = index($0, " — "); if (i > 3) print substr($0, 3, i - 3) }' "$SKIPF" > "$TMPD/risk-unread"
    fi
    printf '## Patch\n'
    while IFS="$(printf '\t')" read -r p kind _; do
        [ -n "$p" ] || continue
        if [ "$kind" = skip ]; then printf 'skipped %s (test, doc or lockfile)\n' "$p"; continue; fi
        if grep -Fxq -- "$p" "$TMPD/risk-unread"; then printf 'skipped %s (left unread by the review)\n' "$p"; continue; fi
        git -C "$W" -c core.quotePath=false diff --no-color --no-ext-diff "$MB" "$S" -- "$p" > "$TMPD/risk-one"
        sz=$(wc -c < "$TMPD/risk-one" | tr -d ' ')
        if [ "$sz" -gt "$MAXB" ]; then printf 'omitted %s (%s bytes)\n' "$p" "$sz"; else cat "$TMPD/risk-one"; fi
    done < "$TMPD/risk-kinds"
}

# -------------------------------------------------------------- stacks ----
# path<TAB>stacks per diff file. Overlays are added from repo signals; the one
# judgment call (is this .md instructing an agent?) is printed as a question
# for the caller to decide, never guessed here.
# The stack a path's own name gives, before any repo overlay.
base_stack() {
    case "$(basename "$1")" in
        *.rb|*.erb|*.haml) printf rails ;;
        *.vue) printf vue ;;
        *.jsx|*.tsx) printf react ;;
        *.py) printf python ;;
        *.js|*.ts) printf nodejs ;;
        *.sh|*.bash) printf shell ;;
        Makefile|makefile|*.mk) printf makefile ;;
        *.php) printf php ;;
        *.md) printf '%s' '-(judge: agent-instructions if the content instructs an AI agent)' ;;
        *) printf - ;;
    esac
}
cmd_stacks() {
    # Paths stay in "$@" — flattening them into one string splits on spaces and
    # globs against the current tree. Only --repo-dir is an option here; any other
    # option must die loudly instead of being fed to basename as a path.
    D=.
    while [ $# -gt 0 ]; do
        case "$1" in
            --repo-dir) D="$2"; shift 2 ;;
            --*) die 1 "open-pr.sh stacks: unknown option $1 — stacks takes only --repo-dir" ;;
            *) break ;;
        esac
    done
    has() { [ -e "$D/$1" ]; }
    lambda_repo=""; { has serverless.yml || has template.yaml || has sam.yaml; } && lambda_repo=1
    laravel_repo=""; { has artisan || { [ -f "$D/composer.json" ] && grep -q 'laravel/framework' "$D/composer.json"; }; } && laravel_repo=1
    wp_repo=""; has wp-config.php && wp_repo=1
    for p in "$@"; do
        stack=$(base_stack "$p")
        case "$stack" in
            python|nodejs)
                if [ -n "$lambda_repo" ] || printf '%s' "$p" | grep -Eq '(^|/)(lambda|lambdas|functions)/'; then
                    stack="$stack,lambda-common"
                fi ;;
            php)
                if [ -n "$laravel_repo" ] || printf '%s' "$p" | grep -Eq 'app/Http/Controllers|resources/views/.*\.blade\.php'; then
                    stack="laravel"
                elif [ -n "$wp_repo" ] || printf '%s' "$p" | grep -Eq 'wp-content/(plugins|themes)/'; then
                    stack="wordpress"
                fi ;;
        esac
        printf '%s\t%s\n' "$p" "$stack"
    done
}

# ---------------------------------------------------------------- push ----
# The repository the PR's branch lives in, `owner/repo`: the base repository as the target names it
# (the vendor's own name of a renamed repo would miss the remote it was matched by), or a fork.
# Empty when the vendor no longer knows it (a deleted fork).
pr_head_repo() {
    case "$V" in
        github) gh api --hostname "$HOST" "repos/$OWNER/$REPO/pulls/$N" \
                    | jq -r --arg base "$OWNER/$REPO" 'if .head.repo.id != null and .head.repo.id == .base.repo.id then $base else .head.repo.full_name // "" end' ;;
        gitlab)
            src=$(gl_mr_cached "$N" | jq -r -n 'input | if (.source_project_id | type) != "number" or (.target_project_id | type) != "number" then error("no MR")
                elif .source_project_id == .target_project_id then "" else .source_project_id end') || return 1
            if [ -z "$src" ]; then printf '%s/%s\n' "$OWNER" "$REPO"
            else glab api "projects/$src" | jq -r '.path_with_namespace // ""'; fi ;;
        bitbucket)
            bb_curl "$BB_API/pullrequests/$N?fields=source.repository.full_name,source.repository.uuid,destination.repository.uuid" \
                | jq -r --arg base "$OWNER/$REPO" 'if .source.repository.uuid != null and .source.repository.uuid == .destination.repository.uuid then $base else .source.repository.full_name // "" end' ;;
    esac
}

# HEAD:branch to the remote whose push URL is the PR's own branch repository on the PR's host — a
# blind `origin` on a multi-remote clone pushes one vendor's PR to another vendor's repository, and
# the base repository of a fork PR is not where its branch lives.
cmd_push() {
    parse_args "$@"
    post_init
    BRANCH=$(req branch)
    check_ident '^[A-Za-z0-9._/-]+$' "$BRANCH"
    D=$(arg dir); [ -n "$D" ] || D=.
    HOST=$(arg host)
    if [ -z "$HOST" ]; then
        case "$V" in github) HOST=github.com ;; gitlab) HOST=gitlab.com ;; bitbucket) HOST=bitbucket.org ;; esac
    fi
    HR=$(pr_head_repo) || HR=""
    [ -n "$HR" ] || die 1 "open-pr.sh push: could not read which repository PR #$N's branch lives in (a deleted fork has none) — surface this to the user as printed."
    check_ident '^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)+$' "$HR"
    REMOTE=$(find_remote "$D" "$HOST" "$HR" push)
    git -C "$D" push "$REMOTE" "HEAD:$BRANCH" \
        || die 1 "push to remote '$REMOTE' ($HOST $HR) failed — surface this to the user as printed; the plugin never works around credentials or forces."
}

# ------------------------------------------------------------ selftest ----
# Registry: `selftest` runs st_<name> for each name in SELFTEST. A check prints one line of detail
# and returns 0 (ok), 1 (fail) or 2 (skip: not this platform). A component adds its check here.
SELFTEST="platform tools jq jxa"
# 1.6, what Debian 12, Ubuntu 22.04 and macOS ship, is the oldest jq these programs run on.
jq_too_old() { case "$(jq --version 2>&1)" in jq-1.[0-5]|jq-1.[0-5][!0-9]*|"jq version "*) return 0 ;; esac; return 1; }
st_platform() {
    os=$(uname -s) arch=$(uname -m) ver=$(uname -r)
    [ "$os" != Darwin ] || { os=macOS; ver=$(sw_vers -productVersion 2>/dev/null || echo "$ver"); }
    how=native
    [ "$(sysctl -n sysctl.proc_translated 2>/dev/null)" != 1 ] || how="Rosetta on arm64"
    printf '%s %s %s (%s)' "$os" "$ver" "$arch" "$how"
}
st_tools() {
    rc=0 got=""
    for t in git jq curl gh glab; do
        if command -v "$t" >/dev/null 2>&1; then got="$got $t"
        else case "$t" in git|jq) rc=1; got="$got $t:MISSING" ;; *) got="$got $t:absent" ;; esac; fi
    done
    printf '%s (git, jq required; gh for GitHub, glab for GitLab, curl for Bitbucket)' "${got# }"
    return $rc
}
# The idioms the scripts rely on, run as they run them.
st_jq() {
    command -v jq >/dev/null 2>&1 || { printf 'jq missing'; return 1; }
    v=$(jq --version 2>&1) || { printf 'jq --version exited %s %s' "$?" "$v"; return 1; }
    ! jq_too_old || { printf '%s: 1.6 or newer is required' "$v"; return 1; }
    bad=""
    ! printf '' | jq -e -n 'input | type == "object"' >/dev/null 2>&1 || bad="$bad; -e -n input passes on empty input"
    printf '{}\n' | jq -e -n 'input | type == "object"' >/dev/null 2>&1 || bad="$bad; -e -n input fails on {}"
    ! printf '[] notice' | jq -c -n '[inputs]' >/dev/null 2>&1 || bad="$bad; [inputs] passes malformed JSON"
    printf '[{"id":"a"}]\n' | jq -e -n --arg id a 'any(inputs | .[]?; .id == $id)' >/dev/null 2>&1 \
        || bad="$bad; any(inputs …; .id == \$id) finds nothing"
    jq -e -n '"ab12" | test("^[a-z]+[0-9]+$") and (capture("(?<n>[0-9]+)").n == "12")' >/dev/null 2>&1 \
        || bad="$bad; regex (test/capture) unavailable, a jq built without oniguruma"
    jq -e -n '"2024-01-01T00:00:00Z" | fromdateiso8601 == 1704067200' >/dev/null 2>&1 \
        || bad="$bad; fromdateiso8601 wrong"
    printf '%s%s' "$v" "$bad"
    [ -z "$bad" ]
}
# The menu bar and the toast, each run with --probe: nothing shows, each writes the marker
# open-pr-watch.sh waits for (the menu bar its pid file, the toast its `shown` file) and quits.
st_jxa() {
    { [ "$(uname -s)" = Darwin ] && command -v osascript >/dev/null 2>&1; } || { printf 'not macOS'; return 2; }
    d=$(mktemp -d "${TMPDIR:-/tmp}/open-pr-selftest.XXXXXX")
    w="$d/data/repo/watch"
    mkdir -p "$w"
    : > "$w/heartbeat"
    printf '{"pid":1,"cwd":"/","term":"iTerm.app","term_session":"w0t0p0:SELFTEST","tty":"","session_id":""}\n' > "$w/watcher.json"
    printf '{"sessions":{"1:review":{"pr":1,"role":"review","repo":"o/r","last_state":"working"}}}\n' > "$w/state.json"
    b=$(cd "$(dirname "$0")" && pwd)
    osascript -l JavaScript "$b/open-pr-menubar.js" --probe "$d/snooze" "$d/menubar.pid" 2700 "$d/data" \
        > "$d/menubar.log" 2>&1 < /dev/null &
    mp=$!
    osascript -l JavaScript "$b/open-pr-toast.js" --probe open-pr selftest probe findings 0 0 "" "$d/snooze" pr \
        "" "" "" "" "" "" "" "" "" "" "" "$d/shown" > "$d/toast.log" 2>&1 < /dev/null &
    tp=$!
    # 50 naps of 0.2 s = 10 s, as `menubar` gives its item; only the test suite shortens it
    i=0; naps=${OPEN_PR_TEST_PROBE_WAIT:-50}
    while { kill -0 "$mp" || kill -0 "$tp"; } 2>/dev/null && [ "$i" -lt "$naps" ]; do sleep 0.2; i=$((i + 1)); done
    kill "$mp" "$tp" 2>/dev/null || :
    mrc=0; wait "$mp" || mrc=$?
    trc=0; wait "$tp" || trc=$?
    out="" rc=0
    if [ "$(cat "$d/menubar.pid" 2>/dev/null)" = "$mp" ] && [ "$mrc" = 0 ]; then out="menu bar ok"
    else rc=1; out="menu bar: exit $mrc, no item: $(tail -n 1 "$d/menubar.log" 2>/dev/null)"; fi
    if [ -e "$d/shown" ] && [ "$trc" = 0 ]; then out="$out, toast ok"
    else rc=1; out="$out; toast: exit $trc, not shown: $(tail -n 1 "$d/toast.log" 2>/dev/null)"; fi
    [ "$rc" = 0 ] || out="$out (inside a shell sandbox osascript cannot reach the window server: run it with the sandbox off)"
    rm -rf "$d"
    printf '%s' "$out"
    return $rc
}
cmd_selftest() {
    [ "$#" = 0 ] || die 4 "open-pr.sh selftest: takes no option"
    fails=0
    for c in $SELFTEST; do
        # A check reports on stdout. Its stderr is dropped: dash prints "Segmentation fault" there
        # for a tool that crashes, which the check already reports by its exit code.
        if out=$( { "st_$c"; } 2>/dev/null ); then st=ok
        else case $? in 2) st=skip ;; *) st=fail; fails=$((fails + 1)) ;; esac; fi
        printf '%s %s: %s\n' "$st" "$c" "$(printf '%s' "$out" | tr '\n' ' ')"
    done
    [ "$fails" = 0 ]
}

# ---------------------------------------------------------------- main ----
# ---------------------------------------------------------------- usage ----
# Layout is parsed by scripts/cli_doc.py: a section header ends in ":", a
# subcommand line is indented 2 spaces, its description 6 (wrapped lines join
# with one space), an exit code line is "  <code>  <meaning>".
usage() {
    cat <<'EOF'
usage: open-pr.sh <subcommand> [--option value ...]
       open-pr.sh --help

Common options:
  `<target>` = `--vendor V --owner O --repo R --pr N --host H` as `target` printed them
  (`pull_number` → `--pr`; a submodule PR: its own). Every vendor-shaped subcommand takes it WHOLE,
  whatever flags a Step writes beside it —
  NOT `target`/`locate-repo`/`data-dir`/`find-memory`/`settings`/`star`/`stacks`/`verify-line`.
  No `--host` ⇒ the vendor's public host.

Subcommands:
  target <url>
      validate + parse → `vendor/owner/repo/pull_number/host` lines
  context [--max-patch-bytes B] [--sections s,…]
      fetch in safe order (Head SHA before Diff, sizes before patch), print `## <label>` sections.
      Default `info,head,files,sizes,diff,commits,comments,ci`; also `reviews,account,threads`.
      `--max-patch-bytes` required with `diff` — omission happens inside the call, never post-hoc
  locate-repo --owner O --repo R --host H
      `<repo_dir>`: pwd, else the one git checkout ≤4 levels below with a remote reaching H's O/R
      (any URL form, an ssh Host alias of H)
  checkout --head-sha S --base B (--repo-dir D | --worktree W --submodule-path P)
      main: worktree add + PR checkout; submodule: init THAT path + checkout into it. Gates the tree
      against S (one retry), fetches `origin/<B>` by explicit refspec; no remote matches the PR's
      host + repo ⇒ exit 5, before any worktree. Prints `worktree=…`. One per
      repo at a time: waits `--lock-timeout` s (120), then exit 1
  verify-line --worktree W --path P --line N --side LEFT|RIGHT --base B
      print that line's REAL content (LEFT = merge-base blob) or `UNCONFIRMABLE <reason>` — the
      caller judges the match
  post --payload F
      create the vendor's unpublished stage. Payload, ONE shape everywhere:
      `{"body","commit_id","comments":[{"path","line","side","body"}]}`. GitHub prints `review_id=…`.
      A comment off every hunk goes on its file, `moved_to_file=<path:line>`; outside the PR's files
      (or refused there) into the overview, `moved_to_overview=<path:line>`
  publish [--review-id I] [--payload F]
      make it visible (GitHub needs `--review-id`; Bitbucket re-takes `--payload`, posts overview
      first). GitLab exit 1: part landed; a re-run never posts twice
  post-verify [--review-id I] [--marker M] [--payload F]
      what the PR actually shows (Bitbucket: `--marker` = the finding marker); last line
      `url=<review overview>` once published (GitLab, Bitbucket: found by `--payload`'s body, else
      the newest plugin one), after its `counts=<json>` (GitHub, GitLab)
  reply --comment-id C --body-file F [--kind line|top] [--thread-id T]
      reply on a thread (`top` = overview-level). GitLab replies into the DISCUSSION — also pass the
      thread holding C
  resolve --thread-id T
      resolve a review thread
  push --branch B [--dir D]
      `HEAD:B` to the remote whose push URL is the PR's branch repository (a fork PR: the fork) on
      the PR's host — never a blind `origin` (none ⇒ exit 5).
      Failure is printed and STOPS the flow; the plugin never works around credentials
  react --comment-id C --emoji E [--kind line|top]
      `top` = conversation comment. `NO-EQUIVALENT` on Bitbucket
  account
      login name, or `UNKNOWN` (marker-only detection)
  commit-url --sha S
      markdown commit link
  review-range --head-sha S --worktree W --base B
      what this review covers: `to=` S in full · `base=` its merge base with `origin/<B>` · `since=`
      the commit this account's previous plugin review covered, an ancestor of S (else empty;
      `UNKNOWN` account ⇒ empty) · `whole=`
      markdown link, text S, to the compare view `base...S` (the whole PR); `base` empty (no
      `origin/<B>`, or S is the merge base) ⇒ S's commit page · `new=` markdown link `since...S`,
      empty when `since` is
  marker --kind finding|reply|claim|report [--comment-id C]
      the marker literal — end every finding/reply with it; `claim` and `report` need C
  data-dir [--repo-dir D] | --set P | --add-root R --dir P | --all
      absolute `<data>` for D (default cwd): the `data_dirs` entry with the nearest `root` at or above
      D, else the default `data_dir`. `--set` records P as the default, `--add-root` maps R and below
      to P; both take `~`/relative, create P, print it. `--all`: every distinct `<data>`, 1 per line.
      A config that is not a JSON object ⇒ exit 1
  find-memory [--repo R]
      memory below the cwd, absolute. Bare: `suggest=<path>` (`notebooks/review` beside the repo, or
      at a non-repo cwd), then `found=<path>` per `notebooks/review` up to one repo deep. `--repo R`:
      `found=<path>` per `notebooks/review/R`
  settings --repo <repo> [--repo-dir D] [--set K --value V]
      `<data>/<repo>/settings.json` (`<data>` for D, default cwd) with read-time defaults applied + computed `doctor_due`,
      `doctor_next_at`. Missing file ⇒ pure defaults, and `memory_dir` + `memory_found` say which directory
      was read and whether its `settings.json` was there; `watch_configured` = node in the file. `--set`: writes
      that one key first (menu bar, watch chat; keys in reference/settings-schema.md), exit 4 on a refused key or value
      `--star` adds `star_ask` (gh says not starred yet, no Later in 30 days)
  star --add | --later
      star open-pr via gh (exit 1: `url=` to star by hand) | quiet `star_ask` for 30 days
  stacks [--repo-dir D] <path>…
      `path<TAB>stack` per file, overlays applied. `.md` = the caller's judgment: agent-instructions
      ⇔ the CONTENT instructs an AI agent; prompt text inside code files adds `agent-instructions`
      onto the base stack

Watch subcommands (the /open-pr:watch session's own; rendered into commands/watch.md):
  list-repos [--dir D]
      every hosted remote of each repo at or below D (default cwd, 3 levels), TSV: dir, remote,
      vendor, owner, repo, host, last commit ISO-8601; no common option
  claim --comment-id C --kind line|top --body-file F [--thread-id T]
      cross-machine lock on trigger C: replies F + claim marker (GitLab: into discussion T, else
      top-level) unless C is claimed already; `claimed <reply id>` if ours is the earliest claim,
      else `taken <login>`
  last-claim
      `{comment_id, kind, thread_id}` replying in the newest claimed trigger's thread, or nothing
  report --comment-id C --kind line|top --body-file F [--thread-id T]
      once per trigger C: replies F + report marker where `claim` answered C; `posted <reply id>`,
      or `reported <id>` when C has a report already (nothing posted)

Diagnostic subcommands (cases/self-repair.md, commands/watch.md and commands/menubar.md call it; rendered nowhere):
  selftest
      checks this machine runs the plugin: platform (OS, version, arch, Rosetta), tools, jq (version
      and the idioms the scripts use), on macOS the menu bar and toast scripts started hidden with
      `--probe` until each writes its on-screen marker. 1 line per check, `ok|fail|skip <check>:
      <detail>`; exit 1 when any fails. Posts nothing, touches no watcher state, leaves no process,
      runs before the jq gate; no option

Case subcommands (rendered nowhere; the cases/ file or Step that calls one names the call there):
  risk-signals --worktree W --base B --head-sha S [--patch --max-patch-bytes M [--skip-list F]]
      `signal<TAB><class><TAB><path:line>` per security-relevant change merge-base..S (no common option), none ⇒ no
      output; `--patch` adds `## Patch`: each file's diff, `omitted`/`skipped` lines in place of one
      over M bytes, a test/doc/lockfile, or a path F (`- <path> — <reason>` lines) lists
  comment --payload F
      post each LINE comment visible at once, never into the posted review, one request each. Payload
      `{"commit_id","comments":[{"path","line","side","body"}]}`; each body ends with its own finding
      marker (none added). `inline=<path:line> id=<id>` per comment posted; a line in no hunk, or a
      file outside the PR, is not posted: `moved_to_overview=<path:line>`. Exit 1 part-way: the
      `inline=` lines printed landed; no bulk undo
  discard --draft-id I
      delete the pending draft `post` exit 8 named, only while it is still that one and this
      plugin's; `DISCARDED`. `NO-EQUIVALENT` on Bitbucket
  edit --comment-id C --body-file F [--kind line|top|review|draft]
      replace comment C's body with F; `EDITED <C>`. Refused (exit 1, nothing sent) unless C is on
      this PR, by the caller's account (`UNKNOWN` ⇒ refused), and its last non-blank line, outside a
      quote or code fence, ends with one of this plugin's markers. F without a marker of its own keeps
      C's marker line. `--kind` (default `line`): GitHub `line` = review comment, `top` = conversation
      comment, `review` = a review's body (pending or submitted); GitLab `draft` = a draft note, any
      other = a note; Bitbucket one kind, `draft` ⇒ `NO-EQUIVALENT`. A pending GitHub review's line
      comments are not covered
  delete --comment-id C [--kind line|top|review|draft]
      remove comment C under `edit`'s refusal rule and kinds; `DELETED <C>`. A submitted GitHub review
      ⇒ `NO-EQUIVALENT` (GitHub deletes only a pending one)

Internal subcommands (open-pr-watch.sh's and the session-title hook's own; no prompt calls them):
  pr-ref <url>
      no network: `<namespace>/<repo> !<n>` (GitLab) or `<namespace>/<repo> #<n>`; takes any host,
      GitLab subgroups and Bitbucket Server, which `target` refuses; exit 4 on a URL it cannot read
  repo-target --repo-dir D [--remote R]
      D's remote R (default origin, else the only one) → `vendor/owner/repo/host` lines; no common option
  triggers [--since T | --backlog] [--mark-file F] [--token K] [--cache-dir C] [--quota-file Q] [--findings-file F2 [--fix-author A] [--fix-prs N,N…]]
      the poll, no `--pr`: comments on open PRs opening with K (default `/open-pr`), not yet claimed or reviewed,
      JSONL; `--backlog`: every age, one per PR (its newest, `"backlog":true`, `"superseded"` = the older
      ids), none by a user without write access; F2 gets
      the reviews this plugin posted on A's PRs or the listed ones; GitHub GETs are conditional on the
      ETags kept in C; Q gets the host's rate limit; exit 9 on the vendor rate limit; contract in
      reference/vendor-interface.md
  open-prs
      every open PR/MR number, 1 per line; no `--pr`; exit 9 on the vendor rate limit

Exit codes:
  0  ok
  1  other — post errors add a `hint:` line
  2  head-SHA gate failed after its one retry
  3  vendor checkout error (e.g. force-push)
  4  invalid PR URL or value
  5  repo dir unresolvable, or no remote there matches the PR's repo
  6  missing credentials
  7  `<data>` not set for that location
  8  `post`: a pending review of yours is already on the PR; nothing posted
  9  vendor rate limit (the watcher's poll)
EOF
}

case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    selftest) shift; cmd_selftest "$@"; exit 0 ;;   # before the jq gate: it reports a missing or old jq
esac
need jq
! jq_too_old || die 1 "open-pr.sh: jq 1.6 or newer is required, found $(jq --version 2>&1). $INSTALL"

TMPD=$(mktemp -d "${TMPDIR:-/tmp}/open-pr.XXXXXX")
cleanup() { repo_unlock; rm -rf "$TMPD"; }
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

sub="${1:-}"; [ -n "$sub" ] && shift || die 1 "open-pr.sh: no subcommand (see --help)"
case "$sub" in
    target)       cmd_target "$@" ;;
    pr-ref)       cmd_pr_ref "$@" ;;
    context)      cmd_context "$@" ;;
    locate-repo)  cmd_locate_repo "$@" ;;
    repo-target)  cmd_repo_target "$@" ;;
    list-repos)   cmd_list_repos "$@" ;;
    triggers)     cmd_triggers "$@" ;;
    open-prs)     cmd_open_prs "$@" ;;
    checkout)     cmd_checkout "$@" ;;
    verify-line)  cmd_verify_line "$@" ;;
    post)         cmd_post "$@" ;;
    publish)      cmd_publish "$@" ;;
    comment)      cmd_comment "$@" ;;
    discard)      cmd_discard "$@" ;;
    edit)         cmd_edit "$@" ;;
    delete)       cmd_delete "$@" ;;
    post-verify)  cmd_post_verify "$@" ;;
    push)         cmd_push "$@" ;;
    reply)        cmd_reply "$@" ;;
    resolve)      cmd_resolve "$@" ;;
    react)        cmd_react "$@" ;;
    claim)        cmd_claim "$@" ;;
    last-claim)   cmd_last_claim "$@" ;;
    report)       cmd_report "$@" ;;
    account)      cmd_account "$@" ;;
    commit-url)   cmd_commit_url "$@" ;;
    review-range) cmd_review_range "$@" ;;
    marker)       cmd_marker "$@" ;;
    data-dir)     cmd_data_dir "$@" ;;
    find-memory)  cmd_find_memory "$@" ;;
    settings)     cmd_settings "$@" ;;
    star)         cmd_star "$@" ;;
    stacks)       cmd_stacks "$@" ;;
    risk-signals) cmd_risk_signals "$@" ;;
    *) die 1 "open-pr.sh: unknown subcommand: $sub (see --help)" ;;
esac
