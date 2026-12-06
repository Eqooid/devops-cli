"""Create a filtered Docker tar context on Windows without a local Docker daemon."""

import gzip
import hashlib
import json
import os
from pathlib import Path
import posixpath
import re
import stat
import sys
import tarfile


class InvalidContext(Exception):
    pass


def compile_pattern(pattern):
    # Match using the Ubuntu builder's slash and escape rules.
    parts = []
    index = 0
    mode = 'exact'
    while index < len(pattern):
        start = index
        char = pattern[index]
        index += 1
        if char == '*':
            if pattern[index:index + 1] == '*':
                index += 1
                if pattern[index:index + 1] == '/':
                    index += 1
                parts.append('(?:.*/)?' if index < len(pattern) else '.*')
                if start == 0:
                    mode = 'suffix'
                elif index == len(pattern) and mode == 'exact':
                    mode = 'prefix'
                else:
                    mode = 'regex'
            else:
                parts.append('[^/]*')
                mode = 'regex'
        elif char == '?':
            parts.append('[^/]')
            mode = 'regex'
        elif char == '\\':
            if index == len(pattern) or (pattern[index].isascii() and pattern[index].isalnum()):
                raise InvalidContext('InvalidDockerignore')
            parts.append(re.escape(pattern[index]))
            index += 1
            mode = 'regex'
        elif char == '[':
            end = index
            while end < len(pattern) and pattern[end] != ']':
                end += 2 if pattern[end] == '\\' else 1
            group = pattern[index:end]
            if end >= len(pattern) or not group or group == '^' or re.search(r'\\[A-Za-z0-9]', group):
                raise InvalidContext('InvalidDockerignore')
            # A leading ! is literal in Docker patterns. Escape Python's nested-set operators.
            group = re.sub(r'\\(.)|([\[&~|])', lambda m: re.escape(m[1] or m[2]), group)
            parts.append('[' + group + ']')
            index = end + 1
            mode = 'regex'
        else:
            parts.append(char if char == '^' else re.escape(char))
    if mode == 'exact':
        return re.compile(re.escape(pattern))
    if mode == 'prefix':
        return re.compile(re.escape(pattern[:-2]) + '.*')
    if mode == 'suffix':
        suffix = pattern[2:]
        root = '|' + re.escape(suffix[1:]) if suffix.startswith('/') else ''
        return re.compile('(?:.*' + re.escape(suffix) + root + ')')
    return re.compile(''.join(parts))


def ignore_rules(data):
    rules = []
    for raw in data.decode('utf-8-sig').split('\n'):
        if raw.startswith('#'):
            continue
        pattern = raw.strip()
        if not pattern:
            continue
        include = pattern.startswith('!')
        if include:
            pattern = pattern[1:].strip()
            if not pattern:
                raise InvalidContext('InvalidDockerignore')
        # Go's filepath.Clean treats multiple leading separators as a single slash.
        pattern = posixpath.normpath(re.sub(r'^/+', '/', pattern)).lstrip('/') or '/'
        if pattern != '.':
            rules.append((include, compile_pattern(pattern)))
    return rules


def excluded(name, rules):
    ancestors = [name]
    while '/' in name:
        name = name.rsplit('/', 1)[0]
        ancestors.append(name)
    ignored = False
    for include, pattern in rules:
        if include == ignored and any(pattern.fullmatch(path) for path in ancestors):
            ignored = not include
    return ignored


def check_regular(path, directory=False):
    info = path.lstat()
    expected = stat.S_ISDIR if directory else stat.S_ISREG
    if getattr(info, 'st_file_attributes', 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT or not expected(info.st_mode):
        raise InvalidContext('UnsafeBuildPath')
    return info


def pack(context, dockerfile, output):
    if not context.is_absolute() or not output.is_absolute() or output.is_relative_to(context):
        raise InvalidContext('UnsafeBuildPath')
    for directory in (*reversed(context.parents), context):
        check_regular(directory, directory=True)
    parts = dockerfile.split('/')
    if any(part in ('', '.', '..') for part in parts) or re.search(r'[:\\\x00-\x1f]', dockerfile):
        raise InvalidContext('UnsafeBuildPath')
    selected = context
    for index, part in enumerate(parts):
        selected = next((path for path in selected.iterdir() if path.name == part), None)
        if selected is None:
            raise InvalidContext('DockerfileUnavailable')
        check_regular(selected, directory=index < len(parts) - 1)
    data = b''
    ignore_source = ''
    for path in (selected.with_name(selected.name + '.dockerignore'), context / '.dockerignore'):
        if not any(entry.name == path.name for entry in path.parent.iterdir()):
            continue
        check_regular(path)
        data = path.read_bytes()
        ignore_source = path.relative_to(context).as_posix()
        break
    rules = ignore_rules(data)
    if excluded(dockerfile, rules):
        raise InvalidContext('DockerfileExcluded')
    has_negations = any(include for include, _ in rules)

    def add_tree(folder):
        for path in sorted(folder.iterdir()):
            name = path.relative_to(context).as_posix()
            ignored = excluded(name, rules)
            info = path.lstat()
            if stat.S_ISLNK(info.st_mode):
                if not ignored:
                    target = os.readlink(path).replace('\\', '/')
                    resolved = posixpath.normpath(posixpath.join(posixpath.dirname(name), target))
                    if target.startswith('/') or ':' in target or resolved == '..' or resolved.startswith('../'):
                        raise InvalidContext('UnsafeBuildPath')
                    entry = archive.gettarinfo(str(path), name)
                    entry.linkname = target
                    archive.addfile(entry)
                continue
            if getattr(info, 'st_file_attributes', 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT:
                if not ignored:
                    raise InvalidContext('UnsafeBuildPath')
                continue
            if not ignored:
                if not (stat.S_ISREG(info.st_mode) or stat.S_ISDIR(info.st_mode)):
                    raise InvalidContext('UnsafeBuildPath')
                if re.search(r'(^|/)(?:\.env(?:$|\.(?!example$|sample$))|\.git(?:/|$)|\.ssh(?:/|$)|'
                             r'\.aws(?:/|$)|\.docker/config\.json$|\.(?:netrc|npmrc|pypirc|git-credentials)$|'
                             r'id_(?:rsa|ed25519|ecdsa|dsa)$)|'
                             r'\.(?:key|p12|pfx)$', name, re.I):
                    raise InvalidContext('ContextCredentialFile')
                entry = archive.gettarinfo(str(path), name)
                entry.uid = entry.gid = 0
                entry.uname = entry.gname = ''
                if entry.isreg():
                    with path.open('rb') as stream:
                        opened = os.fstat(stream.fileno())
                        if (info.st_dev, info.st_ino, info.st_size) != (opened.st_dev, opened.st_ino, opened.st_size):
                            raise InvalidContext('ContextUnreadable')
                        if re.search(rb'-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----', stream.read(4096)):
                            raise InvalidContext('ContextCredentialFile')
                        stream.seek(0)
                        archive.addfile(entry, stream)
                else:
                    archive.addfile(entry)
            if stat.S_ISDIR(info.st_mode) and (not ignored or has_negations):
                add_tree(path)

    # Buildx recognizes gzip before it needs to find a file header past any PAX metadata.
    with output.open('wb') as stream, gzip.GzipFile(filename='', mode='wb', fileobj=stream, mtime=0) as compressed, \
            tarfile.open(fileobj=compressed, mode='w|') as archive:
        add_tree(context)
    with output.open('rb') as stream:
        archive_hash = hashlib.file_digest(stream, 'sha256').hexdigest()
    ignore_hash = hashlib.sha256(ignore_source.encode('utf-8') + b'\0' + data).hexdigest()
    return {'ArchiveHash': archive_hash, 'IgnoreHash': ignore_hash}


if __name__ == '__main__':
    try:
        print(json.dumps(pack(Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]))))
    except InvalidContext as failure:
        print(json.dumps({'Error': str(failure)}))
    except (OSError, ValueError, re.error):
        print(json.dumps({'Error': 'ContextUnreadable'}))
