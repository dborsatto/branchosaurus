#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
#
# The container runs as the host user (see compose.yaml), whose id has no account in the image.
# ssh-keygen, which the commit signing tests run, refuses to work without one, so add it.
if ! getent passwd "$(id -u)" >/dev/null 2>&1; then
    echo "builder:x:$(id -u):$(id -g):builder:${HOME:-/cache/home}:/bin/sh" >>/etc/passwd
fi
exec "$@"
