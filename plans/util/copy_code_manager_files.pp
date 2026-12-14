# @api private
# @summary Copies the Code Manager private key and OAuth token files from the primary to a new replica.
# @param source_host The PE server that has the files: the primary.
# @param target_host The PE server to copy them to: the new replica.
plan peadm::util::copy_code_manager_files(
  Peadm::SingleTargetSpec $source_host,
  Peadm::SingleTargetSpec $target_host,
) {
  # Reads which files to copy with peadm::get_code_manager_config's
  # files_only: the PE Master node group's r10k_private_key, and the private
  # key and OAuth token files that the Code Manager settings in the source's
  # cached catalog name, wherever they were set (such as Hiera data in the
  # control repo). The task checks each file as it does for peadm::migrate,
  # so that a setting that names a system file by mistake, such as an SSH host
  # key, does not replace that file on the target, and lists those that it
  # does not pass. Each file it passes is copied as peadm::migrate copies it
  # to a new primary: to the same path, with mode 0600, owned by pe-puppet,
  # which Code Manager runs as.
  #
  # The files are secrets. Each moves as a file (downloaded through the Bolt
  # project's downloads directory, then uploaded, then the local copy is
  # deleted), never as a plan variable or a task result. The task returns no
  # setting's value but the paths of the files that settings name (which the
  # plan prints), and nothing the plan prints holds a file's contents or any
  # other setting's value.
  #
  # The target is already a working server when this runs, so a failure is a
  # warning, not a failed plan: the plan prints what to copy by hand
  # (documentation/decisions/0001-failures-that-may-end-with-warnings.md, row
  # 20), and goes on to the next file, except after a local copy that cannot
  # be deleted (see the end of the loop). Errors that Bolt raises itself, outside
  # _catch_errors, still fail it.
  $source_target = peadm::get_targets($source_host, 1)
  $target_target = peadm::get_targets($target_host, 1)
  $source_name   = $source_target.peadm::certname()
  $target_name   = $target_target.peadm::certname()
  $copy_as       = 'owned by pe-puppet with mode 0600'

  $read = run_task('peadm::get_code_manager_config', $source_target, 'files_only' => true, '_catch_errors' => true).first
  # The labels are the task's (FILE_LABELS there; this plan's spec compares
  # them with these). The task checks each path already; the plan runs commands as root
  # with them, so it checks them again, as peadm::migrate does.
  $read_error = if !$read.ok {
    peadm::sanitize_log_text($read.error.message, 1000)
  } elsif !($read['files'] =~ Hash[Peadm::Code_manager_file_path, Enum['private key file', 'OAuth token file']]
    and $read['not_copied'] =~ Array[String[1]]
    # catalog is null (undef) when the task could not use or read one.
    and 'catalog' in $read.value and $read['catalog'] =~ Optional[String[1]]
    and $read['warnings'] =~ Optional[Array[String[1]]]) {
    'peadm::get_code_manager_config returned output in an unexpected form'
  }
  if $read_error {
    out::message(@("MSG"/L))
      WARN  Couldn't read the Code Manager settings on ${source_name}, so no Code Manager file was copied to ${target_name} \
      (${read_error}). Code Manager deploys may fail on ${target_name} if it is promoted without the private key and OAuth \
      token files that they use. Next: copy the files that Code Manager settings on ${source_name} name (r10k_private_key, \
      and any such as git_private_key, or the private-key or oauth-token of a git_repositories entry) to the same paths on \
      ${target_name}, ${copy_as}.
      |- MSG
    return()
  }
  # The task's notes: which node group it read, when it is not simply the one
  # named PE Master; a catalog that it could not use or read, or that may be
  # out of date, and what that leaves for you to copy; a check that could not
  # run; and a private key that any user can read or write, or a token file
  # that any user can write. Never a setting's value or a file's contents, and
  # Bolt shows the task's stderr only with --stream, so print them first, as
  # peadm::migrate does.
  $read_notes = $read['warnings'].lest || { [] }
  $read_notes.each |$note| {
    out::message("Warning: ${note}")
  }

  # Each file that the task did not pass, by where it is named, and why (its
  # path only when that is safe to show, so not a key pasted into a setting
  # by mistake).
  $read['not_copied'].each |$problem| {
    out::message(@("MSG"/L))
      WARN  Not copied from ${source_name} to ${target_name}: ${problem}. Code Manager deploys that use that file may fail on \
      ${target_name} if it is promoted without it. Next: check that file on ${source_name}, or the setting that names it; if \
      Code Manager there uses the file, copy it to the same path on ${target_name}, ${copy_as}.
      |- MSG
  }

  $files = $read['files']
  if empty($files) {
    # When the catalog was not read, the task's note above says so, and what
    # to copy by hand.
    if empty($read['not_copied']) {
      $where_named = $read['catalog'] ? {
        undef   => "by r10k_private_key in the PE Master node group; the settings in ${source_name}'s cached catalog were not read",
        default => 'by r10k_private_key in the PE Master node group, or by a setting in its cached catalog',
      }
      out::message(@("MSG"/L))
        No Code Manager private key or OAuth token file is named on ${source_name} (${where_named}), so none is copied \
        to ${target_name}.
        |- MSG
    }
    return()
  }

  # Through the Bolt project's downloads directory, as peadm::migrate copies
  # the files between primaries. A local copy keeps the file's own mode (at
  # least 0600), so a file with group or other read bits is private only
  # because the directory is (see peadm::private_download_dir). download_file
  # empties that directory, but does not recreate it, so this is done once.
  #
  # Unlike migrate's new primary, the replica already runs PE, and a key's
  # directory there may belong to pe-puppet, which could put a symbolic link
  # at the path. So each file is uploaded into a directory that only root can
  # enter, given its mode and owner there, and only then moved to its path
  # with mv -fT, which replaces a link at that path rather than writing
  # through it (a link in a directory above it is still followed). Root
  # commands use the directory's name, so it must match a fixed shape (below).
  $paths = $files.keys.sort
  $private_error = peadm::private_download_dir('code-manager-key')
  $mktemp = if !$private_error {
    run_command('mktemp -d /tmp/peadm-code-manager.XXXXXXXXXX', $target_target, '_catch_errors' => true).first
  }
  # String() gives '' for a result with no stdout.
  $staging = if $mktemp {
    peadm::sanitize_log_text(String($mktemp['stdout']), 1000).strip
  }
  # The regex below is the shape of the name that mktemp's template above
  # gives (ten random characters): keep them in step.
  $setup_error = if $private_error {
    "couldn't make the Bolt project's downloads/code-manager-key directory private: ${private_error}"
  } elsif !$mktemp.ok {
    $mktemp_output = peadm::sanitize_log_text(String($mktemp['merged_output']), 1000).strip
    $mktemp_detail = empty($mktemp_output) ? {
      true    => '',
      default => ": ${mktemp_output}",
    }
    "couldn't make a private directory on ${target_name} to upload them to: ${peadm::sanitize_log_text($mktemp.error.message, 1000)}${mktemp_detail}"
  } elsif $staging !~ /\A\/tmp\/peadm-code-manager\.[A-Za-z0-9]{10}\z/ {
    "couldn't make a private directory on ${target_name} to upload them to: mktemp printed unexpected output: '${staging[0, 100]}'; a directory that it made may be left on ${target_name}: delete it"
  }
  if $setup_error {
    out::message(@("MSG"/L))
      WARN  Couldn't copy the Code Manager files ${paths.join(', ')} from ${source_name} to ${target_name} (${setup_error}). \
      Code Manager deploys that use them may fail on ${target_name} if it is promoted without them. Next: copy them to the \
      same paths on ${target_name}, ${copy_as}.
      |- MSG
    return()
  }

  $paths.each |$index, $path| {
    $what = $files[$path]
    # The local copy is deleted whether or not the copy to the target works.
    $download = download_file($path, 'code-manager-key', $source_target, '_catch_errors' => true).first
    if $download.ok {
      # Into the private directory (see above), whose name was checked. Then,
      # as peadm::migrate does: the file's own directory may not exist yet,
      # and the file goes to pe-puppet, which exists on the replica now it is
      # provisioned. stdlib::shell_escape, not shellquote: for a path that
      # has a ' and a ! shellquote writes "...\!..." in double quotes, which a
      # shell reads as another path.
      $staged = "${staging}/${index}"
      $upload = upload_file($download['path'], $staged, $target_target, '_catch_errors' => true).first
      # umask 022: a directory that mkdir -p makes must let pe-puppet in.
      $place = @("CMD"/L)
        umask 022 && mkdir -p ${stdlib::shell_escape(dirname($path))} && chmod 0600 ${staged} \
        && chown pe-puppet:pe-puppet ${staged} && mv -fT ${staged} ${stdlib::shell_escape($path)}
        |- CMD
      $copy = $upload.ok ? {
        true    => run_command($place, $target_target, '_catch_errors' => true).first,
        default => $upload,
      }
      # See peadm::delete_local_file for why this is not file::delete.
      $local_error = peadm::delete_local_file($download['path'])
    } else {
      $copy = $download
      $local_error = undef
    }

    if $copy.ok {
      out::message("Copied the Code Manager ${what} ${path} from ${source_name} to ${target_name}, ${copy_as}.")
      # The file is on the target, but a secret is left on this machine.
      if $local_error {
        out::message(@("MSG"/L))
          WARN  The Code Manager ${what} ${path} was copied from ${source_name} to ${target_name}, but its copy \
          ${download['path']} on this machine could not be deleted (${local_error}). Next: delete ${download['path']}.
          |- MSG
      }
    } else {
      # A failed command's error message only gives the exit code; its output
      # says why. Stripping text that is not valid UTF-8 raises, so sanitize
      # it first. Bolt's message for a failed file transfer comes from net-scp
      # as binary text that quotes the path, which Puppet can't join with a
      # UTF-8 path that has a non-ASCII character, so sanitize that too.
      $copy_text = peadm::sanitize_log_text(String($copy['merged_output']), 1000).strip
      $copy_output = empty($copy_text) ? {
        true    => '',
        default => ": ${copy_text}",
      }
      $copy_error = peadm::sanitize_log_text($copy.error.message, 1000)
      # What may be left: the file or its directory on the target, if it was
      # being put in place (the private directory, with any copy in it, is
      # deleted below), or a partial file on this machine, from a download cut
      # short, whose path the plan does not know.
      $left_behind = if !$download.ok {
        " A partial copy may be left in the Bolt project's downloads/code-manager-key directory: delete it."
      } elsif $upload.ok {
        " The file, or its directory, may already be on ${target_name}."
      } else {
        ''
      }
      $local_note = $local_error ? {
        String  => " The copy ${download['path']} on this machine could not be deleted either (${local_error}): delete it yourself.",
        default => '',
      }
      out::message(@("MSG"/L))
        WARN  Couldn't copy the Code Manager ${what} ${path} from ${source_name} to ${target_name} \
        (${copy_error}${copy_output}).${left_behind}${local_note} Code Manager deploys that use it may fail on ${target_name} \
        if it is promoted without it. Next: copy ${path} to the same path on ${target_name}, ${copy_as}.
        |- MSG
    }

    # The next download_file would first empty the downloads directory, and
    # fail the plan, outside _catch_errors, on the copy that could not be
    # deleted: stop here instead.
    $not_tried = $paths[$index + 1, -1]
    if $local_error and !empty($not_tried) {
      out::message(@("MSG"/L))
        WARN  Didn't copy the Code Manager files ${not_tried.join(', ')} from ${source_name} to ${target_name}, as a copy \
        on this machine could not be deleted. Code Manager deploys that use them may fail on ${target_name} if it is \
        promoted without them. Next: copy them to the same paths on ${target_name}, ${copy_as}.
        |- MSG
      break()
    }
  }

  # A file whose move failed is still in the private directory.
  $cleanup = run_command("rm -rf ${staging}", $target_target, '_catch_errors' => true).first
  unless $cleanup.ok {
    $cleanup_output = peadm::sanitize_log_text(String($cleanup['merged_output']), 1000).strip
    $cleanup_detail = empty($cleanup_output) ? {
      true    => '',
      default => ": ${cleanup_output}",
    }
    out::message(@("MSG"/L))
      WARN  Couldn't delete the directory ${staging} on ${target_name}, which may hold a copy of a Code Manager file \
      (${peadm::sanitize_log_text($cleanup.error.message, 1000)}${cleanup_detail}). Next: delete ${staging} on ${target_name}.
      |- MSG
  }
}
