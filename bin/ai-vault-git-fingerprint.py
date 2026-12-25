#!/usr/bin/env python3
"""Fingerprint every file in a live-mounted project that can make host Git run a program.

A guest can write to a live mount. Watching only .git/config and .git/hooks is not enough: Git also
follows commondir and gitdir pointers, core.hooksPath, include.path, submodules, linked worktrees,
bare repositories, and a .git that did not exist before. All content is untrusted: never run Git here,
never follow a path out of the project, and never block on a FIFO or an endless device.
"""
import hashlib
import json
import os
import re
import stat
import sys

MAX_FILE_BYTES = 16 * 1024 * 1024


class Fingerprint:
    def __init__(self, root):
        self.root = os.path.realpath(root)
        self.entries = {}
        self.git_dirs = set()

    def inside(self, path):
        real = os.path.realpath(path)
        return real == self.root or real.startswith(self.root.rstrip('/') + '/')

    def read(self, path):
        """Content of a regular file, or None. O_NONBLOCK: opening a FIFO must not hang the host."""
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC)
        except OSError:
            return None
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            os.close(fd)
            return None
        with os.fdopen(fd, 'rb') as stream:
            return stream.read(MAX_FILE_BYTES)

    def add(self, path):
        """Record one file or link. Returns its content for pointer files."""
        name = os.path.relpath(path, self.root)
        try:
            info = os.lstat(path)
        except OSError:
            return None
        parts = [stat.S_IFMT(info.st_mode), info.st_mode & 0o111]
        if stat.S_ISLNK(info.st_mode):
            parts.append(os.readlink(path))
        content = None
        if self.inside(path):
            content = self.read(path)
            if content is not None:
                parts += [hashlib.sha256(content).hexdigest(), os.stat(path).st_size]
        self.entries[name] = hashlib.sha256(json.dumps(parts).encode()).hexdigest()
        return content

    def add_tree(self, path):
        """Record all files below path, such as a hooks folder."""
        if os.path.islink(path) or not os.path.isdir(path):
            self.add(path)
        if not os.path.isdir(path) or not self.inside(path):
            return
        for parent, dirs, files in os.walk(path):
            for name in files + [d for d in dirs if os.path.islink(os.path.join(parent, d))]:
                if not name.endswith('.sample'):
                    self.add(os.path.join(parent, name))

    def add_config(self, path, worktree, depth=0):
        content = self.add(path)
        if content is None or depth > 10:
            return
        section = ''
        for line in content.decode('utf-8', 'replace').splitlines():
            header = re.match(r'\s*\[\s*([A-Za-z0-9.-]+)', line)
            if header:
                section = header.group(1).lower()
                line = line[line.find(']') + 1:]
            item = re.match(r'\s*([A-Za-z][A-Za-z0-9-]*)\s*=\s*(.*)', line)
            if not item:
                continue
            key, value = item.group(1).lower(), item.group(2).strip().strip('"')
            if not value or value.startswith('~'):
                continue
            if section in ('include', 'includeif') and key == 'path':
                target = os.path.join(os.path.dirname(path), value)
                if self.inside(target) and os.path.relpath(target, self.root) not in self.entries:
                    self.add_config(target, worktree, depth + 1)
            elif section == 'core' and key == 'hookspath':
                target = os.path.join(worktree, value)
                if self.inside(target):
                    self.add_tree(target)

    def add_git_dir(self, path, worktree):
        """Record the control files of one repository and everything it points to."""
        real = os.path.realpath(path)
        if real in self.git_dirs or not self.inside(path) or not os.path.isdir(path):
            return
        self.git_dirs.add(real)
        for name in ('config', 'config.worktree'):
            self.add_config(os.path.join(path, name), worktree)
        self.add_tree(os.path.join(path, 'hooks'))
        self.add(os.path.join(path, 'info', 'attributes'))
        self.add(os.path.join(path, 'gitdir'))
        common = self.add(os.path.join(path, 'commondir'))
        if common:
            self.add_git_dir(os.path.join(path, os.fsdecode(common).strip()), worktree)
        for group in ('modules', 'worktrees'):
            # Submodule names may contain slashes, so search for repositories at any depth.
            for parent, dirs, files in os.walk(os.path.join(path, group)):
                if 'HEAD' in files:
                    self.add_git_dir(parent, worktree)
                    dirs[:] = [d for d in dirs if d in ('modules', 'worktrees') or 'objects' not in dirs]

    def scan(self):
        for parent, dirs, files in os.walk(self.root):
            for name in dirs + files:
                # macOS finds .GIT when Git asks for .git.
                if name.casefold() != '.git':
                    continue
                path = os.path.join(parent, name)
                content = self.add(path) if name in files or os.path.islink(path) else None
                if content is None:
                    self.entries.setdefault(os.path.relpath(path, self.root), 'repository')
                    self.add_git_dir(path, parent)
                elif content.startswith(b'gitdir:'):
                    self.add_git_dir(os.path.join(parent, os.fsdecode(content[7:]).strip()), parent)
            dirs[:] = [d for d in dirs if d.casefold() != '.git']
            if 'HEAD' in files and 'objects' in dirs and 'refs' in dirs:
                self.entries[os.path.relpath(parent, self.root)] = 'bare repository'
                self.add_git_dir(parent, parent)
        # Husky keeps the real hooks next to the folder that core.hooksPath names.
        self.add_tree(os.path.join(self.root, '.husky'))
        return self.entries


def main():
    for name, digest in sorted(Fingerprint(sys.argv[1]).scan().items()):
        # JSON escapes control characters: names come from the guest and end up in a terminal.
        print(digest, json.dumps(os.fsencode(name).decode('utf-8', 'replace')), sep='  ')


if __name__ == '__main__':
    main()
