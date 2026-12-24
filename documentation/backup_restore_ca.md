# Backup and Restore Puppet Enterprise CA

## Overview
Backup and restore plans for the Puppet Enterprise CA. This utilises the [puppet_backup](https://www.puppet.com/docs/pe/2023.4/backing_up_and_restoring_pe.html) tool. This plan has scope set to only CERTS, and will backup CA and SSL certificates. The backup plan will create a tarball of the CA and store it by default in the `/tmp` directory. The restore plan will restore the CA from the tarball at the path you provide.

## Notes
There can be some downtime associated with the restore process. Restore will stop PE services, restore the CA, and then start the PE services. This can take a few minutes.

## Usage

### Backup

```bash
bolt plan run peadm::backup_ca target=primary.example.com
```

Backup returns the path of the backup file, `<output_directory>/pe-backup-<timestamp>/ca_backup.tgz`. The backup file contains the CA private key. It is readable by root only; copy it to a safe location off the primary, then delete the `pe-backup-<timestamp>` folder from the primary.

Optionally, "output_directory" can be specified to change the location of the backup file. It must be an absolute Unix path to a directory that already exists. It should be owned by root and not be writable by other users (or, like `/tmp`, have the sticky bit set); the plan does not check this. The plan creates the timestamped folder inside it with mode `0711`, because on a primary whose CA is stored in the database `puppet-backup` writes part of the backup as the `pe-postgres` user. The `pe-postgres` user must therefore be able to traverse `output_directory` and its parents. Home directories are usually not traversable (0750 on Ubuntu 21.04 and later, 0700 on RHEL-family systems), nor is `/root` (0700), so use a directory such as `/tmp` or a root-owned `/var/backups/pe` with mode `0711`. On such a primary the plan checks this before it creates or exports anything, and fails with an error naming the directory if `pe-postgres` cannot reach it. The check is skipped when the primary has no local `pe-postgres` user, as with an external PostgreSQL, because `puppet-backup` then writes nothing as that user. If no command can be run as `pe-postgres` at all, the plan warns and goes on without the check. If the CA export or the backup itself fails, the plan removes the `pe-backup-<timestamp>` folder it created.

```bash
bolt plan run peadm::backup_ca target=primary.example.com output_directory=/custompath
```

On a primary whose CA is stored in the database (for example PE 2025.12.2, 2026.0.1 and 2026.0.2), the plan first runs `puppetserver ca storage --export`, so the CA files in the backup (signed certificates and serial number) match the CA database. The plan reads `/etc/puppetlabs/puppetserver/bootstrap.cfg` to tell where the CA is stored, and fails before exporting or backing up anything if it can't (the new, empty `pe-backup-<timestamp>` folder is left behind).

### Restore

First copy the backup file, as root, to the primary you are restoring. Put it in a directory that is owned by root and not writable by other users, such as `/root`, not directly under a shared directory such as `/tmp`, and keep the file owned by root with mode `0600`. Pass its path on that primary as `file_path`.

```bash
bolt plan run peadm::restore_ca target=primary2.example.com file_path=/root/ca_backup.tgz
```

Restore will stop PE services, restore the CA, and then start the PE services. This can take a few minutes. The plan first reads `/etc/puppetlabs/puppetserver/bootstrap.cfg` to tell where the CA is stored, and fails before restoring anything if it can't.

You can restore onto the primary the backup came from, or onto a different (replacement) primary. When the CA is stored in the database, `puppet-backup` from PE 2025.12.2 and 2026.0.2 on can't issue a different primary's own certificate from the restored CA: it fails with "Cannot sign offline with the CA database's signer". The plan then finishes the restore itself, which takes a few minutes longer:

1. It runs `puppet infrastructure configure` again with the database CA storage service commented out of `bootstrap.cfg`, so the primary's certificate is issued from the restored CA files. If that step fails, the plan stops with `peadm/ca-recovery-failed` and the step's error; see [If configuring again fails](#if-configuring-again-fails).
2. It runs Puppet on the primary, which puts it back on the database CA storage, and waits for the PE services.
3. It checks that the primary is back on the database CA storage, then runs `puppetserver ca storage --import`, so the CA database records the new certificate and the next certificate does not reuse its serial number.

If the restore fails, the plan reports the failing step's error; for `puppet-backup` itself, that is `puppet-backup`'s own output. PE services may be left stopped. If step 2 or 3 fails, the CA has already been restored: don't run `peadm::restore_ca` again (it would repeat the recovery, and `puppet-backup` may refuse the backup). Fix the reported error, then finish the CA restore by hand as described in [Finishing the CA restore by hand](#finishing-the-ca-restore-by-hand). The plan's error message lists these steps.

Until the plan has finished, don't sign certificates on that primary (including autosigning): until step 3 the CA database can give a new certificate the serial number of the primary's own certificate.

Optionally, "recovery_directory" can be specified to change the temporary location where the backup file will be unzipped.

```bash
bolt plan run peadm::restore_ca target=primary2.example.com file_path=/root/ca_backup.tgz recovery_directory=/custompath
```

#### If configuring again fails

The step tries to put `bootstrap.cfg` back before it stops, and keeps the original as `bootstrap.cfg.peadm-restore` until it has.

- **The error gives the step's exit code:** the step has stopped. Check the primary as in the table below.
- **The error says Bolt got no exit code** (for example, the connection dropped): the step's outcome is unknown, and it may still be running. Wait until `pgrep -f '[p]eadm-restore|[p]uppet-infrastructure'` prints nothing on the primary (the brackets stop it matching the command you type), then check the primary as in the table below.

| `/etc/puppetlabs/puppetserver/bootstrap.cfg.peadm-restore` | Host certificate (`puppet config print hostcert`, as root) | What happened | Next step |
|---|---|---|---|
| There | either | The step stopped before putting the original `bootstrap.cfg` back. | Move `bootstrap.cfg.peadm-restore` back over `bootstrap.cfg`, then check the host certificate as in the next rows. |
| Not there | Missing or empty | The step didn't issue the primary's certificate. `bootstrap.cfg` is as it was before the step. | Fix the reported problem (with no exit code, wait until Bolt can reach the primary again). With `peadm::restore_ca`, then run it again. With `peadm::restore`, don't run it again as it is: it would first restore the pe-ca database again, which can fail once the restored CA is on disk. The rest of what that restore was asked to do didn't run either. |
| Not there | There | The step issued the primary's certificate from the restored CA, but the CA database doesn't record it yet. | Finish the CA restore by hand, as below. |

#### Finishing the CA restore by hand

Fix the reported problem, then run `puppet agent -t` on the primary, check that `bootstrap.cfg` loads `database-storage-service` (if not, set the `ca_storage_backend` classification and run `puppet agent -t` again), restart `pe-puppetserver` (`systemctl restart pe-puppetserver`) so it loads that `bootstrap.cfg`, and run `puppetserver ca storage --import`. With `peadm::restore_ca`, that completes the restore; don't run `peadm::restore_ca` again. With `peadm::restore`, the CA is then restored, but the rest of what that restore was asked to do did not run, and the plan can't resume from this point.
