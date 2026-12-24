#!/bin/bash
# PE-49478: print a random 30-character console admin password that meets PE's password
# policy: at least 12 characters, and at least one digit, one uppercase letter, one lowercase
# letter and one special character (the password_minimum_length and *_required console
# settings).
#
# A bare 30-character draw from the set below has no digit about 3 times in 100, and PE's RBAC
# then refuses the password late in the install ("HTTP 403. Password complexity validation
# failed. Passwords must have at least one number."). So the draw is repeated until every
# class is present. It gives up after 100 attempts, so a broken tr or an unreadable
# /dev/urandom is an error and not a hang.
#
# The set is letters, digits and 30 punctuation characters. '$' is left out on purpose: the PE
# installer interpolates the password inside a double-quoted Puppet string, so a '$' followed
# by word characters fails the install with "Undefined variable" (PE-47082). A backslash is
# never emitted either, and nothing should add one without checking how the installer quotes
# the password. GNU and BSD tr read the `\]` in the set as an escaped ']'; the guard in the
# loop covers a tr that reads it as a backslash and a ']'.
set -eu
export LC_ALL=C

attempts=0
while [ "${attempts}" -lt 100 ]; do
  attempts=$((attempts + 1))
  candidate=$(tr -dc 'A-Za-z0-9!"#%&'\''()*+,-./:;<=>?@[\]^_`{|}~' </dev/urandom | head -c 30)

  [ "${#candidate}" -eq 30 ] || continue
  case "${candidate}" in *'\'* | *'$'*) continue ;; esac
  case "${candidate}" in *[0-9]*) ;; *) continue ;; esac
  case "${candidate}" in *[A-Z]*) ;; *) continue ;; esac
  case "${candidate}" in *[a-z]*) ;; *) continue ;; esac
  case "${candidate}" in *[!A-Za-z0-9]*) ;; *) continue ;; esac

  printf '%s\n' "${candidate}"
  exit 0
done

echo "generate_console_password: no 30-character draw met the policy after ${attempts} attempts (is tr working and /dev/urandom readable?)" >&2
exit 1
