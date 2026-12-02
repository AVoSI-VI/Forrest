import std/[algorithm, tables]

import commitbase, configcmd, stage
import ../lib/[repopath, serializeinteractions]
import ../TYPEDEFS/tagObj

proc fail(message: string) =
    echo message
    quit(QuitFailure)

proc list_tags*(repoDir: string = ""): seq[string] =
    result = @[]
    let repo = resolve_repo_dir(repoDir)
    for name in return_tags_as_table(repo).keys():
        result.add(name)
    result.sort()

proc create_tag*(name, targetRef, message: string, force: bool = false, repoDir: string = ""): tuple[tag: TagObj, error: string] =
    let repo = resolve_repo_dir(repoDir)
    if not is_valid_ref_name(name):
        return (TagObj(), "invalid tag name: " & name)
    var tags = return_tags_as_table(repo)
    if tags.hasKey(name) and not force:
        return (TagObj(), "tag already exists: " & name)
    let loaded = load_ref(targetRef, repo)
    if loaded.error.len > 0:
        return (TagObj(), loaded.error)
    var tag = TagObj(oid: loaded.oid, annotated: false)
    if message.len > 0:
        tag.annotated = true
        tag.message = message
        tag.tagger = author_name(repo) & " <" & author_email(repo) & ">"
        tag.timestamp = rfc3339_utc_now()
    tags[name] = tag
    serialize_and_write_tags(tags, repo)
    (tag, "")

proc delete_tag*(name: string, repoDir: string = ""): string =
    let repo = resolve_repo_dir(repoDir)
    var tags = return_tags_as_table(repo)
    if not tags.hasKey(name):
        return "tag does not exist: " & name
    tags.del(name)
    serialize_and_write_tags(tags, repo)
    ""

proc run_tag*(args: seq[string], message: string = "", delete: bool = false, force: bool = false) =
    let repo = open_repo()
    if delete:
        if message.len > 0 or force:
            fail("--delete cannot be combined with --message or --force")
        if args.len == 0:
            fail("--delete requires a tag name")
        for name in args:
            let err = delete_tag(name, repo)
            if err.len > 0:
                fail(err)
            echo "deleted tag " & name
        return
    if args.len == 0:
        if message.len > 0 or force:
            fail("tag name required")
        for name in list_tags(repo):
            echo name
        return
    if args.len > 2:
        fail("too many arguments")
    let name = args[0]
    let target = if args.len == 2: args[1] else: "HEAD"
    let created = create_tag(name, target, message, force, repo)
    if created.error.len > 0:
        fail(created.error)
    echo name & " -> " & created.tag.oid
