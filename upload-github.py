#!/usr/bin/env python3
"""Interactive GitHub uploader for Linux."""

import hashlib
import json
import os
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
from pathlib import Path


GITHUB = "github.com"
LOGIN = r"[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*"
REPO = r"[A-Za-z0-9_.-]{1,100}"
MAX_BLOB_SIZE = 100 * 1024 * 1024
WORKFLOWS = ".github/workflows/"


class UploadError(Exception):
    pass


def run(args, *, env=None, cwd=None, check=True):
    result = subprocess.run(
        args, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE
    )
    if check and result.returncode:
        detail = (result.stderr or result.stdout).decode("utf-8", errors="replace").strip()
        raise UploadError(detail or f"{args[0]} 失败，退出码 {result.returncode}。")
    return result


def prompt(label, default=""):
    suffix = f" [{default}]" if default else ""
    return input(f"{label}{suffix} > ").strip() or default


def confirm(label):
    return prompt(f"{label} [y/N]").lower() in {"y", "yes", "是"}


def valid_name(name):
    return re.fullmatch(REPO, name) and name not in {".", ".."} and not name.lower().endswith(".git")


def read_target(update):
    label = "已有仓库网址或 所有者/仓库名" if update else "GitHub 用户名、个人主页或新仓库网址"
    while True:
        value = re.sub(r"^(?:https://)?github\.com/", "", prompt(label), flags=re.I).rstrip("/")
        owner, slash, name = value.partition("/")
        if name.lower().endswith(".git"):
            name = name[:-4]
        if re.fullmatch(LOGIN, owner) and len(owner) <= 39:
            if slash and valid_name(name):
                return owner, name
            if not slash and not update:
                return owner, ""
        print("请输入有效的 GitHub 用户名或仓库地址。")


def github_env():
    env = os.environ.copy()
    git_context = {
        "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE",
        "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE",
        "GIT_CONFIG", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT",
        "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL",
    }
    for key in git_context | {"GH_DEBUG", "GH_HOST", "GH_PROMPT_DISABLED"}:
        env.pop(key, None)
    env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull, GIT_TERMINAL_PROMPT="0")
    return env


def api(env, *args, check=True):
    return run(["gh", "api", "--hostname", GITHUB, *args], env=env, check=check)


def get_session(env, login):
    supplied = env.get("GH_TOKEN") or env.get("GITHUB_TOKEN")
    token_env = {key: value for key, value in env.items() if key not in {"GH_TOKEN", "GITHUB_TOKEN"}}
    candidates = [supplied] if supplied else []
    stored = run(
        ["gh", "auth", "token", "--hostname", GITHUB, "--user", login],
        env=token_env, check=False,
    )
    if stored.returncode == 0 and stored.stdout.strip():
        candidates.append(stored.stdout.decode().strip())
    for token in candidates:
        session = dict(token_env, GH_TOKEN=token)
        response = api(session, "--include", "user", check=False)
        if response.returncode:
            continue
        headers, body = response.stdout.replace(b"\r\n", b"\n").split(b"\n\n", 1)
        user = json.loads(body)
        if user["login"].lower() != login.lower():
            continue
        scopes = next(
            (line.partition(b":")[2].decode() for line in headers.splitlines()
             if line.lower().startswith(b"x-oauth-scopes:")),
            None,
        )
        return session, user, scopes
    return None


def interactive_gh(env, *args):
    auth_env = {key: value for key, value in env.items() if key not in {"GH_TOKEN", "GITHUB_TOKEN"}}
    if subprocess.call(["gh", "auth", *args, "--hostname", GITHUB], env=auth_env):
        raise UploadError("GitHub 授权失败或已取消。")


def login_to_github(env, login):
    while True:
        session = get_session(env, login)
        if session:
            print(f"已连接 GitHub 账号 {session[1]['login']}。")
            return session
        if not confirm(f"通过浏览器授权 GitHub 账号 {login}？"):
            raise UploadError("已取消 GitHub 登录。")
        interactive_gh(env, "login", "--web")


def authorize_workflows(env, session, files):
    auth_env, user, scopes = session
    if not any(path.startswith(WORKFLOWS) for path in files):
        return auth_env
    if scopes is None or "workflow" in {scope.strip() for scope in scopes.split(",")}:
        return auth_env
    if not confirm("变更包含 Actions 工作流，申请 workflow 权限？"):
        raise UploadError("已取消工作流授权。")
    interactive_gh(env, "switch", "--user", user["login"])
    interactive_gh(env, "refresh", "--scopes", "workflow")
    stored_env = {key: value for key, value in env.items() if key not in {"GH_TOKEN", "GITHUB_TOKEN"}}
    updated = get_session(stored_env, user["login"])
    if not updated or "workflow" not in {item.strip() for item in (updated[2] or "").split(",")}:
        raise UploadError("未获得 workflow 权限。请检查授权账号和令牌权限。")
    return updated[0]


def read_source(label="本地项目文件夹或单个文件路径", *, optional=False):
    while True:
        value = prompt(label)
        if optional and not value:
            return None
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        if value:
            path = Path(value).expanduser()
            try:
                kind = path.lstat().st_mode
                if path.name.lower() != ".git" and (stat.S_ISDIR(kind) or stat.S_ISREG(kind)):
                    return path.resolve()
            except OSError as error:
                print(error)
        print("请选择可读取的普通文件或目录。")


def copy_project(source, destination, blocked, excluded):
    copied = []
    if source.is_file():
        if source.name in blocked:
            raise UploadError(f"文件与远程链接或子模块同名。{source.name!r}")
        shutil.copy2(source, destination / source.name)
        return [source.name]

    def walk_error(error):
        raise error

    for parent, directories, files in os.walk(source, onerror=walk_error):
        current = Path(parent)
        relative = current.relative_to(source)
        directories[:] = [
            name for name in directories
            if name.lower() != ".git" and not (current / name).is_symlink()
            and current / name != excluded
        ]
        for name in directories:
            if (relative / name).as_posix() in blocked:
                raise UploadError(f"目录与远程链接或子模块同名。{str(relative / name)!r}")
        (destination / relative).mkdir(parents=True, exist_ok=True)
        for name in files:
            path = current / name
            if name.lower() == ".git" or not stat.S_ISREG(path.lstat().st_mode):
                continue
            target = relative / name
            if target.as_posix() in blocked:
                raise UploadError(f"文件与远程链接或子模块同名。{str(target)!r}")
            shutil.copy2(path, destination / target)
            copied.append(target.as_posix())
    return copied


def git(directory, env, *args, check=True):
    return run(["git", *args], cwd=directory, env=env, check=check)


def remote_git(directory, env, *args, check=True):
    return git(directory, env, "-c", "credential.helper=", "-c",
               "credential.helper=!gh auth git-credential", *args, check=check)


def choose_branch(directory, env, default):
    refs = remote_git(directory, env, "ls-remote", "--heads", "origin").stdout
    branches = [os.fsdecode(line.split(b"\t", 1)[1][len(b"refs/heads/"):])
                for line in refs.split(b"\n") if line]
    if not branches:
        print(f"仓库还没有分支，首次提交将使用 {default}。")
        return default, ""
    print("远程仓库分支")
    for branch in branches:
        print(f"  {branch}" + ("（默认）" if branch == default else ""))
    while True:
        branch = prompt("要更新的分支", default if default in branches else "")
        if branch in branches:
            break
        print("请输入上方列出的分支名，注意大小写。")
    remote_git(directory, env, "fetch", "--no-tags", "--depth=1", "origin", f"refs/heads/{branch}")
    git(directory, env, "-c", "core.symlinks=false", "checkout", "--quiet",
        "--detach", "--no-recurse-submodules", "FETCH_HEAD")
    base = git(directory, env, "rev-parse", "HEAD").stdout.decode().strip()
    return branch, base


def stage(directory, env, source, excluded):
    entries = git(directory, env, "ls-files", "--stage", "-z").stdout.split(b"\0")
    blocked = {
        os.fsdecode(entry.split(b"\t", 1)[1]) for entry in entries
        if entry.startswith((b"120000 ", b"160000 "))
    }
    copied = copy_project(source, directory, blocked, excluded)
    if source.is_file():
        git(directory, env, "--literal-pathspecs", "add", "--force", "--", source.name)
    elif copied:
        eligible = git(directory, env, "ls-files", "--cached", "--others", "--exclude-standard", "-z")
        included = set(eligible.stdout.split(b"\0"))
        paths = [os.fsencode(path) for path in copied if os.fsencode(path) in included]
        if paths:
            (directory / ".git/upload-paths").write_bytes(b"\0".join(paths) + b"\0")
            git(directory, env, "--literal-pathspecs", "add",
                "--pathspec-from-file=.git/upload-paths", "--pathspec-file-nul")

    diff = git(directory, env, "diff", "--cached", "--name-status", "--no-renames", "-z").stdout
    parts = diff.split(b"\0")[:-1]
    changes = {}
    for status, path in zip(parts[::2], parts[1::2]):
        if status not in {b"A", b"M"}:
            raise UploadError(f"检测到不支持的文件变更。{os.fsdecode(path)!r}")
        changes[os.fsdecode(path)] = "新增" if status == b"A" else "修改"
    return changes


def commit(directory, env, user, changes):
    message = ""
    while not message:
        message = prompt("提交信息")
    (directory / ".git/upload-message").write_text(message + "\n", encoding="utf-8")
    email = f"{user['id']}+{user['login']}@users.noreply.github.com"
    git(directory, env, "-c", f"user.name={user['login']}", "-c", f"user.email={email}",
        "commit", "--quiet", "--no-gpg-sign", "--cleanup=verbatim", "--file=.git/upload-message")
    tree = git(directory, env, "ls-tree", "-r", "-l", "-z", "HEAD").stdout
    files = {}
    for entry in tree.split(b"\0")[:-1]:
        meta, name = entry.split(b"\t", 1)
        path = os.fsdecode(name)
        if path in changes:
            _, kind, _, size = meta.split()
            if kind != b"blob" or int(size) > MAX_BLOB_SIZE:
                raise UploadError(f"文件无法上传或超过 GitHub 的 100 MiB 限制。{path!r}")
            files[path] = int(size)
    if files.keys() != changes.keys():
        raise UploadError("提交文件与待推送清单不一致。")
    return files


def read_repo_name(default):
    while True:
        name = prompt("新仓库名", default)
        if valid_name(name):
            return name
        print("请输入 GitHub 仓库名，可用英文字母、数字、连字符、下划线和点。")


def create_repository(env, login, name, private):
    visibility = "私有" if private else "公开"
    while True:
        response = api(env, "--method", "POST", "user/repos", "-f", f"name={name}",
                       "-F", f"private={str(private).lower()}", check=False)
        if response.returncode == 0:
            return f"https://{GITHUB}/{login}/{name}.git"
        detail = (response.stdout + response.stderr).decode("utf-8", errors="replace")
        if "already exists" not in detail.lower():
            raise UploadError(f"无法确认仓库已创建。请检查 https://{GITHUB}/{login}/{name}\n{detail.strip()}")
        print(f"仓库名 {name} 已被占用，请另取名称。")
        name = read_repo_name("")
        if not confirm(f"改用 {login}/{name}（{visibility}）并推送？"):
            raise UploadError("已取消创建仓库。")


def push(directory, env, branch, base, commit_id, update):
    ref = f"refs/heads/{branch}"
    options = [f"--force-with-lease={ref}:{base}"] if update else []
    while True:
        result = remote_git(directory, env, "push", *options, "origin", f"HEAD:{ref}", check=False)
        if not result.returncode:
            return
        message = (result.stdout + result.stderr).decode("utf-8", errors="replace").strip()
        print(message, file=sys.stderr)
        head = remote_git(directory, env, "ls-remote", "origin", ref, check=False)
        if head.returncode == 0 and head.stdout.rstrip() == f"{commit_id}\t{ref}".encode():
            return
        if update and any(text in message for text in ("stale info", "fetch first", "non-fast-forward")):
            raise UploadError("远程分支已变更。请重新运行脚本，基于最新分支核对并提交。")
        if not confirm("推送失败，是否重试？"):
            raise UploadError("推送尚未确认完成。")


def read_release_file(label):
    while True:
        path = read_source(label, optional=True)
        if path is None or path.is_file():
            return path
        print("请选择单个文件。")


def release_rows(env, endpoint, query):
    response = api(env, "--paginate", f"{endpoint}?per_page=100", "--jq", query)
    return [line.split("\t") for line in response.stdout.decode().splitlines()]


def file_digest(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def release_assets(env, endpoint, release_id):
    rows = release_rows(
        env, f"{endpoint}/releases/{release_id}/assets",
        '.[] | [.name, .state, .digest] | @tsv',
    )
    assets = {}
    for name, state, digest in rows:
        if state != "uploaded" or not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
            raise UploadError(f"草稿附件 {name} 尚未就绪或缺少 SHA-256。请在 GitHub 检查该附件。")
        assets[name] = digest[7:]
    return assets


def collect_release_files(existing, scratch):
    checksum_name = "SHA256SUMS.txt"
    hashes = {name: digest for name, digest in existing.items() if name != checksum_name}
    uploads = {}
    while True:
        path = read_release_file("发行附件文件路径（可多次输入，回车结束）")
        if path is None:
            break
        name = path.name
        if not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.-]*", name) or name.lower() == checksum_name.lower():
            print("请使用由英文字母、数字、下划线、点和连字符组成的附件文件名。SHA256SUMS.txt 会自动生成。")
            continue
        digest = file_digest(path)
        if name in hashes and hashes[name] != digest:
            raise UploadError(f"附件 {name} 与已选或已上传的同名文件内容不同。")
        hashes[name] = digest
        if name not in existing:
            uploads[name] = path
    if hashes:
        checksum = scratch / checksum_name
        checksum.write_text(
            "".join(f"{hashes[name]}  {name}\n" for name in sorted(hashes)),
            encoding="ascii",
        )
        hashes[checksum_name] = file_digest(checksum)
        if checksum_name not in existing:
            uploads[checksum_name] = checksum
    if checksum_name in existing and existing[checksum_name] != hashes.get(checksum_name):
        raise UploadError("草稿已有不同的 SHA256SUMS.txt。请在 GitHub 核对草稿附件后再继续。")
    return hashes, uploads


def publish_release(env, user, repo):
    full_name = repo["full_name"]
    endpoint = f"repos/{full_name}"
    tag_query = '.[] | [.name, .commit.sha] | @tsv'
    tags = dict(release_rows(env, f"{endpoint}/tags", tag_query))
    if tags:
        print("远程标签")
        for version in tags:
            print(f"  {version}")
    while True:
        tag = prompt("发布标签，如 v1.2.0")
        if re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._/-]*", tag):
            check = run(["git", "check-ref-format", f"refs/tags/{tag}"], env=env, check=False)
            if check.returncode == 0:
                break
        print("请输入有效的版本标签。")

    release_id = None
    for version, candidate, draft in release_rows(
        env, f"{endpoint}/releases", '.[] | [.tag_name, .id, .draft] | @tsv'
    ):
        if version == tag:
            if draft != "true":
                raise UploadError(f"标签 {tag} 已有发布的 Release，请选择新版本号。")
            release_id = candidate
            print(f"将继续已有草稿 {tag}。")
            break
    target = tags.get(tag)
    if not target:
        if release_id:
            raise UploadError(f"草稿 {tag} 的标签不存在，请先核对该草稿的目标提交。")
        branches = dict(release_rows(env, f"{endpoint}/branches", tag_query))
        if not branches:
            raise UploadError("仓库需要至少一个包含提交的分支。")
        default = repo["default_branch"]
        print("远程仓库分支")
        for branch in branches:
            print(f"  {branch}" + ("（默认）" if branch == default else ""))
        while True:
            branch = prompt("选择发布分支", default if default in branches else "")
            if branch in branches:
                target = branches[branch]
                break
            print("请输入上方列出的分支名，注意大小写。")
    if not re.fullmatch(r"[0-9a-f]{40}", target):
        raise UploadError("未能验证标签的目标提交。")

    with tempfile.TemporaryDirectory(prefix="github-release-") as work:
        if not release_id:
            title = prompt("Release 标题", tag)
            notes = read_release_file("发布说明文件路径（回车自动生成）")
            fields = ["-f", f"tag_name={tag}", "-f", f"target_commitish={target}",
                      "-f", f"name={title}", "-F", "draft=true"]
            if notes:
                fields += ["-F", f"body=@{notes}"]
            else:
                fields += ["-F", "generate_release_notes=true"]
        existing = release_assets(env, endpoint, release_id) if release_id else {}
        hashes, uploads = collect_release_files(existing, Path(work))
        print(f"将发布 {full_name} 的 {tag}，目标提交 {target}。")
        for name in sorted(hashes):
            print(f"  {name}")
        if not confirm("发布为最新正式版？"):
            raise UploadError("已取消发布。")

        try:
            if tag not in tags:
                email = f"{user['id']}+{user['login']}@users.noreply.github.com"
                annotated = api(
                    env, "--method", "POST", f"{endpoint}/git/tags",
                    "-f", f"tag={tag}", "-f", f"message=Release {tag}",
                    "-f", f"object={target}", "-f", "type=commit",
                    "-f", f"tagger[name]={user['login']}", "-f", f"tagger[email]={email}",
                    "--jq", ".sha",
                ).stdout.decode().strip()
                api(env, "--method", "POST", f"{endpoint}/git/refs",
                    "-f", f"ref=refs/tags/{tag}", "-f", f"sha={annotated}")
            if not release_id:
                response = api(env, "--method", "POST", f"{endpoint}/releases", *fields)
                release_id = json.loads(response.stdout)["id"]
            for path in uploads.values():
                run(["gh", "release", "upload", tag, str(path), "--repo",
                     f"{GITHUB}/{full_name}"], env=env)
            if release_assets(env, endpoint, release_id) != hashes:
                raise UploadError("上传后的附件与预览不一致。")
            if dict(release_rows(env, f"{endpoint}/tags", tag_query)).get(tag) != target:
                raise UploadError("远程标签已变更，草稿已保留。")
            published = api(env, "--method", "PATCH", f"{endpoint}/releases/{release_id}",
                            "-F", "draft=false", "-f", "make_latest=true")
            print(f"发布成功 {json.loads(published.stdout)['html_url']}")
        except (UploadError, OSError, ValueError, KeyboardInterrupt):
            print(f"可在 GitHub 检查 {full_name} 的标签 {tag} 和发布草稿，再选择同一标签继续。",
                  file=sys.stderr)
            raise


def main():
    print("1、新建\n2、更新\n3、发布 Release")
    choice = ""
    while choice not in {"1", "2", "3"}:
        choice = prompt("请选择操作 [1/2/3]")
    update = choice == "2"
    release = choice == "3"
    missing = [tool for tool in ("git", "gh") if shutil.which(tool) is None]
    if missing:
        raise UploadError("请先用系统包管理器安装 " + "、".join(missing) + "。")

    env = github_env()
    owner, name = read_target(update or release)
    login = owner
    if update or release:
        current = api(env, "user", "--jq", ".login", check=False)
        default = current.stdout.decode().strip() if current.returncode == 0 else owner
        login = prompt("用于推送的 GitHub 用户名", default)
    session = login_to_github(env, login)
    auth_env, user, _ = session

    remote = None
    if update or release:
        repo = json.loads(api(auth_env, f"repos/{owner}/{name}").stdout)
        if repo["archived"] or repo["disabled"] or repo.get("permissions", {}).get("push") is False:
            raise UploadError("当前账号无法推送到该仓库。请检查仓库状态和写入权限。")
        if release:
            publish_release(auth_env, user, repo)
            return
        remote = f"https://{GITHUB}/{repo['full_name']}.git"

    scratch = Path(tempfile.mkdtemp(prefix="github-upload-")).resolve()
    directory = scratch / "repo"
    preserve = False
    try:
        directory.mkdir()
        git(directory, auth_env, "init", "--quiet", "--template=")
        git(directory, auth_env, "symbolic-ref", "HEAD", "refs/heads/main")
        branch, base = "main", ""
        if update:
            git(directory, auth_env, "remote", "add", "origin", remote)
            branch, base = choose_branch(directory, auth_env, repo["default_branch"])
        source = read_source()
        if scratch == source or scratch in source.parents:
            raise UploadError("请选择临时目录之外的上传路径。")
        private = True
        if not update:
            suggested = re.sub(r"[^A-Za-z0-9_.-]+", "-", source.name if source.is_dir() else source.stem)
            name = read_repo_name(name or suggested.strip("-.")[:100])
            visibility = ""
            while visibility not in {"private", "public"}:
                visibility = prompt("可见性，输入 public 选择公开", "private").lower()
            private = visibility == "private"
        changes = stage(directory, auth_env, source, scratch)
        if not changes:
            print("没有需要推送的改动。")
            return
        files = commit(directory, auth_env, user, changes)
        for path, size in files.items():
            print(f"  {changes[path]} {path!r} ({size} 字节)")

        if update:
            print(f"目标 {remote[:-4]}，分支 {branch}。")
            if not confirm("提交并推送上述变更？"):
                raise UploadError("已取消更新。")
        elif not confirm(f"创建 {user['login']}/{name}（{'私有' if private else '公开'}）并推送上述变更？"):
            raise UploadError("已取消创建仓库。")
        auth_env = authorize_workflows(env, session, files)
        commit_id = git(directory, auth_env, "rev-parse", "HEAD").stdout.decode().strip()
        preserve = True
        if not update:
            remote = create_repository(auth_env, user["login"], name, private)
            git(directory, auth_env, "remote", "add", "origin", remote)
        push(directory, auth_env, branch, base, commit_id, update)
        preserve = False
        print(f"上传成功 {remote[:-4]}，分支 {branch}\n提交 {commit_id}")
    finally:
        if preserve:
            print(f"已保留临时提交 {directory}", file=sys.stderr)
            if remote:
                ref = f"refs/heads/{branch}"
                opts = [f"--force-with-lease={ref}:{base}"] if update else []
                args = ["git", "-C", str(directory), "-c", "credential.helper=", "-c",
                        "credential.helper=!gh auth git-credential", "push", *opts, remote, f"HEAD:{ref}"]
                print(f"核对 GitHub CLI 当前账号为 {user['login']} 后，可在终端重试。", file=sys.stderr)
                print(" ".join(shlex.quote(arg) for arg in args), file=sys.stderr)
        else:
            shutil.rmtree(scratch)


if __name__ == "__main__":
    try:
        main()
    except (UploadError, OSError, ValueError, EOFError, KeyboardInterrupt) as error:
        print(str(error) or "已取消。", file=sys.stderr)
        sys.exit(1)
