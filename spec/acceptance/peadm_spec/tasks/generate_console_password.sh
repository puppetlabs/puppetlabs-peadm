#!/bin/bash
# PE-49478: print a random 30-character console admin password that meets PE's default
# password policy: at least 12 characters, and at least one digit, one uppercase letter,
# one lowercase letter and one special character.
#
# This replaces a bare `tr -dc ... | head -c 30` in install_test_cluster.pp. That draw
# left out the digit about 3 times in 100, and PE's RBAC then refused the password late in
# the install ("HTTP 403. Password complexity validation failed. Passwords must have at
# least one number."). The draw below is the same one; it is repeated until every class is
# present.
#
# The set is unchanged: letters, digits and 30 punctuation characters. Two characters are
# left out on purpose. '$' is one: the PE installer interpolates the password inside a
# double-quoted Puppet string, so a '$' followed by word characters fails the install with
# "Undefined variable". A backslash is the other: the `\]` in the set below is an escaped
# ']', so tr never emits one.
set -eu
export LC_ALL=C

while :; do
  candidate=$(tr -dc 'A-Za-z0-9!"#%&'\''()*+,-./:;<=>?@[\]^_`{|}~' </dev/urandom | head -c 30)

  [ "${#candidate}" -eq 30 ] || continue
  case "${candidate}" in *[0-9]*) ;; *) continue ;; esac
  case "${candidate}" in *[A-Z]*) ;; *) continue ;; esac
  case "${candidate}" in *[a-z]*) ;; *) continue ;; esac
  case "${candidate}" in *[!A-Za-z0-9]*) ;; *) continue ;; esac

  printf '%s\n' "${candidate}"
  exit 0
done
