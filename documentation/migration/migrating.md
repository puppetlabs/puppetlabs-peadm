# Migrate your Puppet Enterprise (PE) installation  

## Introduction to PEADM migration 

If your PE installation is managed by PEADM, you can migrate your PE installation to new infrastructure using the `peadm::migrate` plan. The plan will perform a backup of your ‘core’ PE infrastructure – primary, primary replica, PE PostgreSQL server, PE PostgreSQL server replica, and then migrate your data and configuration over to the new infrastructure you specify. Once your core infrastructure is migrated you can then move agents and compilers to work with your newly migrated PE installation. 

**Important:** If your PE installation is not managed by PEADM, you cannot use the `peadm::migrate` plan. For information about converting to a PEADM-managed installation, see [Convert](https://github.com/puppetlabs/puppetlabs-peadm/blob/main/documentation/convert.md).  

 
## Using `migrate` to migrate your PE installation 
When you run the `migrate` plan you will specify the hostname (FQDN) of the old primary server you are migrating from and the replacement infrastructure you are migrating to – this will include the hostname (FQDN) of the new primary, and hostnames of your replica, PE-PostgreSQL server and PE-PostgreSQL replica server if they are present. You can also optionally specify a new PE version to upgrade your migrated PE installation to – the PE version used on the old primary server will be used on the new one of this parameter is not supplied. 

### Running the `migrate` plan 
The plan accepts the following parameters: 

* _\<old_primary_host\>_ - The FQDN and certname of the PE primary server you are migrating from 
* _\<new_primary_host\>_ - The FQDN and certname of the new PE primary server you are migrating to. Bolt must reach it by its certname: give the inventory target that certname as its name, or set its `certname` var and also add the certname as its `alias`, spelled exactly as the certname (Bolt names are case-sensitive). The plan checks this before it connects to any host and fails with `peadm/migration-target-mismatch` otherwise, because the restore step reaches the new primary by its certname (see [Backup and restore](../backup_restore.md)). 
* _\<replica_host\>_ - [Optional] The FQDN and certname of the new PE Primary replica server 
* _\<primary_postgresql_host\>_ - [Optional] The FQDN and certname of the new PE PostgreSQL server 
* _\<replica_postgresql_host\>_ - [Optional] The FQDN and certname of the new replica PE PostgreSQL server 
* _\<upgrade_version\>_ - [Optional] The PE version to upgrade to 
* _\<license_key_file\>_ - [Optional] Path to a local PE license file (on the Bolt controller) to install on the new primary. Cannot be combined with `license_key_content` 
* _\<license_key_content\>_ - [Optional] PE license content to install on the new primary. Cannot be combined with `license_key_file` 
* _\<download_mode\>_ - [Optional] How the PE installer reaches the new hosts: `direct` (default) or `bolthost` 
* _\<pe_installer_source\>_ - [Optional] URL of the PE installer for the old primary's PE version 
* _\<upgrade_pe_installer_source\>_ - [Optional] URL of the PE installer for `upgrade_version` 
* _\<keep_backup\>_ - [Optional] Keep the copies of the migration backup on the Bolt controller and the new primary after a successful migration. See [Migration backup](#migration-backup) 

To perform a basic migration from one PE primary server to another run the following command: 
``` 
bolt plan run peadm::migrate old_primary_host=\<old_primary_host\> new_primary_host=\<new_primary_host\> 
``` 

To migrate an Extra Large installation with Disaster Recovery enabled run the following command: 
``` 
bolt plan run peadm::migrate  
old_primary_host=\<old_primary_host\>                         
new_primary_host=\<new_primary_host\> 
replica_host=\<replica_host\> 
primary_postgresql_host=\<primary_postgresql_host\> 
replica_postgresql_host=\<replica_postgresql_host\> 
upgrade_version=2025.2.0 
``` 

Please note, the optional parameters and values of the plan are as follows. 

<!-- table --> 
| Parameter | Default value | Description | 
| ------------------------- | ------------- | ------------------------------------------------------------------------------------------------------------------------------ | 
| `replica_host` | `undef` | By default, no PE replica will be set up unless this value is supplied. | 
| `primary_postgresql_host` | `undef` | By default, no PE PostgreSQL server will be set up unless this value is supplied. | 
| `replica_postgresql_host` | `undef` | By default, no PE PostgreSQL replica server will be set up unless this value is supplied. | 
| `upgrade_version` | `undef` | By default, the new PE installation will be set up with the PE version used on the old primary server. The user can pass in a newer version to upgrade using this parameter, e.g. 2025.1.0 |  
| `license_key_file` | `undef` | By default, the PE license is copied from the old primary server (`/etc/puppetlabs/license.key`, or `/etc/puppetlabs/suite-license.lic` if `license.key` is missing, unreadable, blank, or the task that reads it fails). Supply a local license file to use a different license. See [Licenses](#licenses) for what happens when no license is found. |
| `license_key_content` | `undef` | Same as `license_key_file`, but takes the license text instead of a file path. |
| `download_mode` | `direct` | How the PE installer reaches the new hosts, for both the install and the optional upgrade. `direct` has each new host download the installer itself. `bolthost` downloads the installer to the machine running Bolt and uploads it to the new hosts (for example over SSH), so the new hosts don't need internet access. `bolthost` can't be used with the `pcp` transport. |
| `pe_installer_source` | `undef` | URL to download the PE installer from for the old primary's PE version (the version the new primary is first installed at), e.g. an internal mirror. By default the standard public source is used. |
| `upgrade_pe_installer_source` | `undef` | URL to download the PE installer from for `upgrade_version`. Only used when `upgrade_version` is set. By default the standard public source is used. |
| `keep_backup` | `false` | By default, the copies of the migration backup on the Bolt controller and the new primary are deleted when the migration succeeds. Set to `true` to keep them. See [Migration backup](#migration-backup). |

Both installer URLs must end in the standard file name, `puppet-enterprise-<version>-<platform>.tar.gz`, with no query string: `<version>` is the old primary's PE version for `pe_installer_source` and `upgrade_version` for `upgrade_pe_installer_source`, and `<platform>` is the new primary's platform. Before taking the backup, `migrate` checks the file names and checks that each installer can be downloaded from where it will be downloaded (the new hosts, or the Bolt machine with `download_mode=bolthost`), so a wrong URL or missing network access fails the plan before anything has changed. The download check is skipped when the Bolt machine runs Windows.

### Licenses

When a license is found or supplied, it is installed on the new primary as `/etc/puppetlabs/license.key`. The old primary's license files are only read when neither `license_key_file` nor `license_key_content` is given. The plan fails before anything is changed if both are given, if `license_key_content` is blank, or if `license_key_file` does not exist, cannot be read, or is a blank file.

If no license is found on the old primary, or it cannot be read, the migration continues and the new primary is installed without a license key. The plan prints a message beginning `Warning:` in that case (and another when the migration finishes). It cannot tell a missing file from an unreadable or blank one. If the task that reads the file itself fails, the file path and the task's error message are printed as well, even when the other file then supplies a license.

The license is handled as plain text, as it is by `peadm::install`. Bolt can print it to the terminal when run with `-v` or `--log-level debug` (for example when the plan reads it from the old primary), and it can appear in `bolt-debug.log`, which Bolt writes by default. Protect that log and any captured output when migrating a licensed installation. Supplying `license_key_file` rather than `license_key_content` keeps the license text out of your shell history and the process list.

### Migrating when the new hosts can't reach the internet

By default (`download_mode=direct`), each new host downloads the PE installer itself, so it needs internet access. If the new hosts can't reach the internet, use one of these options.

**Option 1: let the Bolt machine download the installer.** Pass `download_mode=bolthost`. The machine running Bolt downloads each installer and uploads it to the new hosts (for example over SSH), so only that machine needs internet access and about 1 GB of free space in `/tmp` per installer:
```
bolt plan run peadm::migrate
old_primary_host=\<old_primary_host\>
new_primary_host=\<new_primary_host\>
download_mode=bolthost
```

**Option 2: no internet access at all.** Pre-stage the installers on the Bolt machine:
1. Find the old primary's PE version (`cat /opt/puppetlabs/server/pe_version` on the old primary) and the new primary's platform, for example `el-8-x86_64`.
2. On a machine with internet access, download `puppet-enterprise-<version>-<platform>.tar.gz` and its `.asc` signature from `https://s3.amazonaws.com/pe-builds/released/<version>/`. If you set `upgrade_version`, also download the installer for that version.
3. Verify each tarball. PEADM only checks that a staged file exists, not that it's complete or genuine:
   ```
   gpg --verify puppet-enterprise-<version>-<platform>.tar.gz.asc puppet-enterprise-<version>-<platform>.tar.gz
   ```
4. Copy the tarballs to `/tmp` on the Bolt machine (the staging directory used by `peadm::install` and `peadm::upgrade`). Keep the file names exactly as downloaded.
5. Run `migrate` with `download_mode=bolthost`, as in option 1. PEADM uploads the staged tarballs instead of downloading them.

**Option 3: use an internal mirror.** If the new hosts can reach an internal web server, host the installers there and point `pe_installer_source` and `upgrade_pe_installer_source` at them. This works with either `download_mode`:
```
bolt plan run peadm::migrate
old_primary_host=\<old_primary_host\>
new_primary_host=\<new_primary_host\>
upgrade_version=2025.2.0
pe_installer_source=https://mirror.example.com/pe/puppet-enterprise-2023.8.11-el-8-x86_64.tar.gz
upgrade_pe_installer_source=https://mirror.example.com/pe/puppet-enterprise-2025.2.0-el-8-x86_64.tar.gz
```

**Note:** on a Windows Bolt machine, PEADM downloads the installer without checking the server's TLS certificate or the installer's signature. If you run Bolt on Windows, pre-stage installers you have verified, or use a Linux or macOS Bolt machine.

### Migration backup

`migrate` backs up the old primary with `peadm::backup` (`backup_type => migration`) and restores that backup on the new primary. The backup holds PE secrets, including the CA, so treat every copy of it as sensitive. There are three copies:

* on the old primary, as `/tmp/pe-backup-<timestamp>.tar.gz`;
* on the Bolt controller, in the Bolt project's `downloads/backup/<old primary>/` directory;
* on the new primary, as `/tmp/pe-backup-<timestamp>.tar.gz`, which `peadm::restore` also unpacks to `/tmp/pe-backup-<timestamp>/`.

The plan prints where the backup is as soon as it exists on the old primary, and where every copy is before it uploads the backup to the new primary. `peadm::restore` removes the directory it unpacks the backup to when it succeeds; if it fails, that directory is left on the new primary and the plan says where it is. When the migration succeeds, it deletes the copies on the Bolt controller and the new primary, and prints each one it removed. Set `keep_backup` to `true` to keep them; the plan then lists them again at the end. The old primary's copy is never deleted: the plan says where it is, so you can delete it or archive it somewhere safe. If the migration fails, nothing is deleted, so you can retry or clean up using the locations printed earlier.

If a copy cannot be deleted, the migration has still finished, but the plan fails with the error kind `peadm/backup-cleanup-failed` and names each copy that is left. Delete them yourself.

### Code Manager

The new primary keeps the PE Master node group from its own install, not the old one, so `migrate` carries the old primary's Code Manager settings across, from two places: the old PE Master node group, and the old primary's last catalog (see [Settings from the old primary's catalog](#settings-from-the-old-primarys-catalog)).

**From the PE Master node group.** `migrate` reads these `puppet_enterprise::profile::master` settings from the old PE Master node group, as class parameters or, failing that, configuration data:

* `r10k_remote`
* `r10k_private_key`
* `r10k_known_hosts`, a list of entries that each have a `name`, `type` and `key`, all non-empty text (other attributes, such as `target`, are allowed). If the node group does not set it, it is taken from the old primary's catalog (see below), or else from its `pe.conf`. PE's installer does not copy this setting from `pe.conf` into the node group, so a primary installed with `peadm::install`'s `r10k_known_hosts` has it only in `pe.conf`.
* `r10k_git_provider`

**Which node group is read.** `migrate` finds the old primary's PE Master node group by where it is and what it has, so a renamed group is found if it has the `puppet_enterprise::profile::master` class. When the PE Infrastructure group can be identified (the node group directly under All Nodes that has the `puppet_enterprise` class; if several have it, the one named `PE Infrastructure`), the PE Master group is one of its direct children: one that has the `puppet_enterprise::profile::master` class, or one that is named `PE Master` (a PE Master group that has no such class). Compiler groups that have the class are below PE Master, not direct children. A group named `PE Master` that is not a direct child of the PE Infrastructure group is not used. If the PE Infrastructure group cannot be identified, only a node group named `PE Master` is looked for.

If several children qualify, `migrate` uses the one that is both named `PE Master` and has the class, but only if exactly one is. A group that is named `PE Master` and has the class is used even when a renamed group has the class too, so keep that name for the real PE Master group only. In any other case the plan stops, because a group made to be taken for PE Master must not be used quietly, and it names the groups. It also stops when no group qualifies, and when several groups are named `PE Master` and the PE Infrastructure group cannot be identified. The plan fails with the error kind `peadm/code-manager-settings-unreadable`; the task's own kind, `peadm/pe-master-group-ambiguous` or `peadm/pe-master-group-missing`, is in `details.task_error_kind`, and the message says what it looked for.

When the group it reads is not named `PE Master`, when it chose between several, or when several groups could be the PE Infrastructure group, the plan prints a message beginning `Warning:` that says so, before it checks the settings, and prints one again when the migration finishes. (The task also writes it to stderr, which Bolt shows only with `--stream`.)

#### Settings from the old primary's catalog

Code Manager can also be set up outside the PE Master node group's class parameters, for example in Hiera data in your control repository: several control repositories with `puppet_enterprise::master::code_manager::sources`, and the SSH key they use with `puppet_enterprise::master::code_management::git_private_key`, often in node-specific data such as `data/nodes/<old primary>.yaml`. Such a file is named after the old primary, so it does not apply to the new one. So `migrate` also reads the values that the old primary's last catalog used for the `puppet_enterprise::master::code_manager` and `puppet_enterprise::master::code_management` classes, wherever they were set (Hiera data, `pe.conf`, or the PE Master node group's configuration data), and carries these settings:

* of `puppet_enterprise::master::code_manager`: `sources`, `invalid_branches`, `environmentdir`, `purge_allowlist`, `authenticate_webhook`, `full_deploy`, `r10k_trace`, `deploy_pool_size`, `deploy_pool_cleanup_interval`, `download_pool_size`, the `timeouts_*` settings, and the deprecated `private_key` and `git_settings`
* of `puppet_enterprise::master::code_management`: `git_repositories`, `git_private_key`, `git_oauth_token`, `git_default_ref`, `git_proxy`, `forge_proxy`, `forge_baseurl`, `r10k_config_mode`, `r10k_remote`, `r10k_proxy` and `git_provider`
* `r10k_known_hosts`, which is carried as `puppet_enterprise::profile::master::r10k_known_hosts`, because the profile always passes its own value to `code_management`

Other settings of these classes are not carried. A setting is carried only when it is set: not when it is empty, and not when it has PE's default value, so that the new primary keeps PE's defaults. The defaults compared against are those of PE 2025.12; if your PE version has a different default for one of these settings, that default is carried as if it were set. A setting that the PE Master node group already carries is not carried again (`git_private_key` is the group's `r10k_private_key`, and `git_provider` its `r10k_git_provider`). `r10k_known_hosts` is taken from the PE Master node group if it has it, or else from the catalog, or else from the old primary's `pe.conf`. Settings that are host-specific, such as the certname, ports, and the data and cache directories, or that PE sets itself, are never carried.

The catalog is the one that the old primary's Puppet agent last received and cached, `/opt/puppetlabs/puppet/cache/client_data/catalog/<old primary>.json`, which only root can read. It is not read from PuppetDB: any server that PuppetDB allows to submit catalogs, such as a compiler, could submit one for the old primary there. If you changed these settings since the old primary's last Puppet run, run Puppet on it before you migrate. When the plan carries settings from the catalog, its message about them says how long ago the catalog was cached. The plan also prints a message beginning `Warning:`, and again when the migration finishes, but carries on, when the catalog is older than twice the agent's run interval (`runinterval`), which suggests that the agent is disabled, failing or in noop mode, and when the catalog was compiled in an environment other than the one in the agent's `puppet.conf` (Puppet's default, `production`, if it sets none). Where the classifier sets the node's environment, the agent's own is not used, so that warning is expected. Settings changed since the catalog was compiled are not carried: set them on the new primary after the migration, or, to have them carried, run Puppet on the old primary before you run `migrate`.

If the old primary has no cached catalog that the task can use (there is none, as when the agent's cache was cleared, or it is not a catalog or not the old primary's own, or has no `puppet_enterprise::profile::master` class), `migrate` carries on without it. (A cached catalog that exists but cannot be read stops it, as described below.) It prints a message beginning `Warning:` that says why, and another that says what that leaves out, and prints both again when the migration finishes. Without the catalog, `migrate` carries only the PE Master node group's `r10k_remote`, `r10k_private_key`, `r10k_known_hosts` and `r10k_git_provider` (`r10k_known_hosts` from the old primary's `pe.conf` if the group does not set it), and copies only the `r10k_private_key` file. Other Code Manager settings are not carried. The group's other `r10k_*` and `code_manager_*` settings (apart from `code_manager_auto_configure`), and all of its configuration data for the Code Manager classes, are named as not carried; settings set outside the group, such as in Hiera data in your control repository, are neither carried nor named, and the files they name are not copied. Set them on the new primary after the migration, or, to have them carried, run Puppet on the old primary (with its agent enabled) before you run `migrate`.

These settings go into the new primary's `pe.conf`, by their Hiera keys, with the PE Master node group's settings above. PE reads `pe.conf` on every Puppet run as the data of its `puppet_enterprise` module, the lowest Hiera layer, so Hiera data in your control repository and node group configuration data override it. PE also copies `pe.conf` to a DR replica with file sync, so the replica has these settings when it is promoted. The plan prints the names of the settings it carries from the catalog, and which catalog it read (when it was cached, and the environment it was compiled in), before the backup, and the names again when the migration finishes. If you keep them in node-specific Hiera data, add a file for the new primary, such as `data/nodes/<new primary>.yaml`, so that the settings are where you manage them again.

Because the carried settings stay in `pe.conf`, deleting one from your Hiera data or the PE Master node group later does not remove it: the new primary falls back to the value in `pe.conf`. For example, if you delete `puppet_enterprise::master::code_manager::sources` from `data/nodes/<new primary>.yaml`, Code Manager keeps deploying the repositories carried from the old primary. Changing a value there still works, since it overrides `pe.conf`, unless your Hiera data sets `lookup_options` to merge that key: the `pe.conf` value is then merged in, so a repository you remove from `sources` is still deployed. To remove a setting, also delete its key from `/etc/puppetlabs/enterprise/conf.d/pe.conf` on the new primary, then run Puppet on it.

**Settings from the catalog that hold a secret are not carried.** These are `puppet_enterprise::master::code_management::forge_authorization_token` (or `code_manager`'s, when `code_management`'s is not set), the deprecated `puppet_enterprise::master::code_manager::forge_settings`, any setting that the catalog marks sensitive, and any setting from the list above that holds a secret:

* a URL with a password in it, such as `https://user:password@host/...` or a proxy `user:password@proxy:3128`, even one that is not a valid URL; or a URL whose user name is a token, as some Git hosts take one, which the task recognises by the prefixes of GitHub and GitLab tokens or by a length of 30 characters or more (a user name alone, such as `https://user@bitbucket.org/...`, is not a secret);
* a sensitive value inside it;
* a `password`, `passphrase` or `authorization-token` in a `git_repositories` entry, or in the deprecated `git_settings` or its `repositories`.

For `sources` and `git_repositories`, only the entries that hold a secret are left out: the setting is carried with its other entries, and the plan prints a message beginning `Warning:` that names the entries left out and what is lost (Code Manager does not deploy a source left out, and uses the global Git settings for a repository whose `git_repositories` entry is left out), and names them again when the migration finishes. It names a source by its name when that is a plain one (up to 29 letters, digits, `_`, `.` or `-`, and not like a token), and otherwise, like a `git_repositories` entry, by its position. A source whose name looks like a URL with a credential is left out too. Positions count from 0 in the old primary's setting, so `[1]` is the second entry. To add them back, set the whole setting for the new primary, in Hiera data or the PE Master node group, which then overrides the carried one in `pe.conf`. Any other setting is left out whole, as is `sources` or `git_repositories` when every entry holds a secret or the catalog marks it sensitive, and the deprecated `git_settings` when any part of it holds one. If `sources` is left out, until it is set for the new primary, Code Manager there deploys only the repository in `r10k_remote`, if one is set. If `git_repositories` is left out, none of the repositories' own Git settings (keys, tokens, proxies) is carried, so until you set it, Code Manager on the new primary fetches them with the global Git settings, which can fail. The plan prints a message beginning `Warning:` naming each setting left out (for `sources` and `git_repositories`, it says what is lost), and names them again when the migration finishes. Set them on the new primary after the migration. The files that a setting or entry left out names are still copied (see below).

#### Deploy keys and token files

`migrate` passes the settings to `peadm::install` as `pe_conf_data`, so they are written to the new primary's `pe.conf` and PE configures Code Manager with them at install. Each file that the settings name is copied from the old primary to the same path on the new primary, once, through the Bolt project's `downloads` directory:

* private keys (SSH keys, and GitHub App keys): the PE Master node group's `r10k_private_key`, and from the catalog, `git_private_key`, the `private-key` and `github-app-key` of each `git_repositories` entry, and the deprecated `private_key` and `git_settings`;
* files that hold an OAuth token, which r10k reads: `git_oauth_token`, and the `oauth-token` of each `git_repositories` entry and of the deprecated `git_settings`.

Before anything is copied, each one is checked on the old primary. Its path must be absolute, with no `..` segment or control character, and must not end in `/`, and the file must not itself be a symbolic link: the file is copied by its path, and with Bolt's `run-as` that copies a link itself, so name the file it links to in the setting instead (the error names it). A symbolic link to a directory in the path is fine. It must be a regular file that is not empty and is at most 64 KiB, that `pe-puppet`, which Code Manager runs as, can read: the task reads it as `pe-puppet`, so an ACL that lets `pe-puppet` read it counts. A private key's first line must begin one (`-----BEGIN ... PRIVATE KEY-----`). A token file must hold one token, in the characters r10k allows in one, and its mode must not let other users read it. These checks keep a setting that names a system file by mistake, such as an SSH host key or `/etc/hostname`, from replacing that file on the new primary. They check what kind of file it is, not that it is the right one, and the file is copied a little after it is checked, so they do not stop a user who can write the file's directory on the old primary from swapping it in between. The plan lists every file that fails them in one error. A private key that any user can read or write, or a token file that any user can write, is copied all the same, and the plan prints a message beginning `Warning:` that names the file and says so, and again when the migration finishes. The file's directory is created on the new primary if it does not exist, and the file is set to mode 0600. After the install, the plan gives each file to the `pe-puppet` user (PE does that itself only when `git_private_key` is set, for the files under `/etc/puppetlabs/puppetserver/ssh` and that key); if it cannot, it prints a message beginning `Warning:` that names the files, and again when the migration finishes, and carries on. A file can be at any absolute path, and the plan replaces any file already at that path on the new primary, so check these settings on the old primary first. Each local copy is deleted afterwards, whether or not the copy to the new primary works; if it cannot be deleted, the plan stops and names it. If the run is interrupted, or a download itself fails, check `downloads/code-manager-key` in the Bolt project and delete anything left there.

This happens before the backup. The plan stops if:

* it cannot find or read the old PE Master node group;
* the old primary's cached catalog exists but cannot be read (`peadm/catalog-unreadable`; the error gives the system's reason);
* the old primary's cached catalog is older than the PE Master node group's settings (`peadm/catalog-out-of-date`), because the group's configuration data has another value for a setting that `migrate` carries from the catalog, or the group's `code_manager_auto_configure` differs from the catalog's. Run Puppet on the old primary, then try again (without a cached catalog that it can use, `migrate` carries on, as described above);
* a file that a setting names is not one to copy, as described above (`peadm/invalid-key-file`; the error names where each file is named, such as the entry of `git_repositories`, and when a value is not an absolute path it does not print it, since a key pasted into the setting would otherwise be printed);
* any of the PE Master node group's settings, or `r10k_known_hosts`, has a value of the wrong type (the error names the setting, where it was read from and what was expected);
* a file cannot be copied or its local copy deleted (the error names the files already copied).

For the first four, the plan fails with the error kind `peadm/code-manager-settings-unreadable`, and the task's own kind is in `details.task_error_kind` (`peadm/catalog-unreadable` there is also the kind of an unexpected error while the task read a catalog; report that one). A setting from the catalog is fixed where it is set (Hiera data in the control repo, `pe.conf`, or the PE Master node group's configuration data), and then Puppet must run on the old primary so that its cached catalog has the change; deploy the control repo first if the setting is in Hiera data there. Nothing has been backed up or installed at that point, though after a failed copy or local delete the files or their directories may already be on the new primary. Fix the cause and run `migrate` again.

If you give `replica_host`, `migrate` runs `peadm::add_replica` after the restore, which copies to the replica the files that the new primary's PE Master node group and cached catalog name ([The Code Manager files](../add_replica.md#the-code-manager-files)). It prints a line beginning `WARN` for each file it cannot copy while it runs; these are not repeated when the migration finishes. A file that a setting which is not carried names (one that holds a secret, or an entry of `git_repositories` that holds one) is copied to the new primary, but may not be copied to the replica: `add_replica` copies only the files that a setting on the new primary names, and a setting that is not carried names one there only if your Hiera data sets it for the new primary too. The plan prints a message beginning `Warning:` that names those files before `add_replica` runs, and again when the migration finishes. The list can include files that a carried entry of the same `git_repositories` setting names, which `add_replica` does copy. Once you set those settings on the new primary, copy any of the files that the replica does not have from the new primary to the same paths on it, owned by `pe-puppet` with mode 0600, before you promote it.

#### Settings that are not carried

These Code Manager settings are named, not carried:

* the other `r10k_*` and `code_manager_*` settings of `puppet_enterprise::profile::master` on the old PE Master node group (for example `code_manager_certname`); `r10k_proxy` is carried from the catalog as a `code_management` setting, and `r10k_postrun` is named by its `code_management` name;
* configuration data for `puppet_enterprise::master::code_manager` or `puppet_enterprise::master::code_management` on that group, unless it is one of the settings listed above for the catalog (it is then carried, left at PE's default, or named as a secret) (without a catalog that the task can use, all of it is named, as described above). When Code Manager is off on the old primary, its catalog has no `puppet_enterprise::master::code_manager` class, so all of the group's configuration data for that class is named, although it had no effect on the old primary. The plan prints a message beginning `Warning:` that says so, and again when the migration finishes: set that data on the new primary only if you want it;
* from the catalog, `puppet_enterprise::master::code_manager::post_environment_hooks` and `puppet_enterprise::master::code_management::r10k_postrun`, webhooks and a command that can hold a credential and may work only on the old primary, and `r10k_config_group` when it is not `pe-puppet`, a group that the new primary may not have when PE is installed on it.

`code_manager_auto_configure` is the exception: `migrate` always turns Code Manager on. The plan prints a message beginning `Warning:` naming each setting it does not carry, and names them again when the migration finishes. Set them on the new primary after the migration.

The migration backup does not include Puppet Server's own files (`peadm::backup` leaves out the `config` scope for a migration), so these are not carried either:

* SSH host keys in `/opt/puppetlabs/server/data/puppetserver/.ssh/known_hosts`, the file r10k reads them from. PE writes `r10k_known_hosts` into that file, each entry as its `name` and `host_aliases`, so those are written again on the new primary. The plan prints a message beginning `Warning:`, and again when the migration finishes, that names (by host names and key type, at most 20 entries and 5 host names each) the host names that the `r10k_known_hosts` it carries does not cover for their key type, and counts those whose host names are hashed, which it cannot check. A certificate authority's key (`@cert-authority`) is shown with that marker: `sshkey` cannot write one, so only copying the file carries it. A short key type in `r10k_known_hosts`, such as `rsa`, matches the full one PE writes, such as `ssh-rsa`. Add those hosts to `r10k_known_hosts`, or copy the file to the same path on the new primary, before Code Manager deploys there, or deploys from those hosts fail host key checking. Copying the file also keeps any entries the task leaves out, such as `@revoked` keys.
* Code Manager settings in a file in `/etc/puppetlabs/puppetserver/conf.d` other than PE's own `code-manager.conf` and `code-manager-database.conf`. The task checks the `.conf` files there (the first 1 MiB of each; it does not follow a symbolic link) for a `code-manager` key that starts a line, which finds the usual ways to set one (`code-manager: {`, `code-manager {`, `code-manager.sources = ...`); it does not check Puppet Server's other kinds of configuration file there. The plan prints a message beginning `Warning:` that names those files, by path only, and again when the migration finishes; it does not print the settings in them. Copy them to the new primary, or move their settings into Hiera data or the PE Master node group.

The plan's own messages name settings but do not print their values. They do print the names of sources left out because they hold a secret (or their positions, when a name is not a plain one), and the host names and key types of SSH host keys, never the keys. File paths are printed when the task finds a file that is not one to copy, when a copy, or the delete of its local copy, fails (with the files already copied), when the plan cannot give the files to `pe-puppet`, in the warning about files that `add_replica` may not copy to a replica, in the warnings about the catalog, the files to copy, the SSH host keys file and conf.d files, and, with `replica_host`, in `add_replica`'s messages about the files it copies to the replica. The task that reads the settings returns them as sensitive values, which Bolt hides in its output, except with `--stream`, which prints the task's raw output first. The settings are then passed to `peadm::install` as plain text, as they would be if you supplied them to `peadm::install` yourself, so they can appear in `bolt-debug.log` and in `-v` output. Apart from the PE Master node group's `r10k_remote`, a URL with a credential in it is not carried, as far as the task can tell one (see above); if a URL of yours holds one, protect that log and any captured output, and avoid `--stream`.

### Purging the old nodes

After it restores the backup, `migrate` purges the old cluster's nodes (the old primary, replica, PostgreSQL hosts, compilers and legacy compilers) from the new primary with `puppet node purge`. The restore's last Puppet run builds the new primary's file-sync client list from PuppetDB, which still lists the old nodes, and the purge comes after that run. On a live migration (PE 2025.12.1), the first Puppet run after the purge also changed the CA infrastructure inventory and the client-tools node list (`/etc/puppetlabs/client-tools/services.conf`), which had named the old primary too, and a `puppet-code deploy --wait` before that run waited for the purged primary to sync until the sync timeout passed (300 seconds). So until the new primary runs Puppet again, those lists keep naming the purged nodes.

When it purges at least one node, `migrate` runs Puppet once on the new primary, straight after the last purge and before it adds the new database and replica hosts. In practice this is every migration, because the old primary is always among the purged nodes. After the run, `migrate` waits for pe-puppetserver on the new primary to be ready (its status on port 8140), as the restore does after its own Puppet run, and fails if it doesn't come up. PuppetDB, the console and the orchestrator are not checked there.

If that Puppet run fails, the migration carries on, as long as pe-puppetserver then comes up: the old nodes are purged and the new primary is restored, and earlier versions of `migrate` ran the steps that follow (adding the database and replica hosts, enabling the agent, the upgrade and deleting the migration backup copies) without this run. The plan prints a message beginning `WARN` that gives the cause (the `Error:` lines of the run's output, or the end of its output if there are none) and tells you to fix it and then run `puppet agent -t` on the new primary. Until a Puppet run there succeeds, the lists above may still name the purged nodes.

The PuppetDB and RBAC certificate allowlists are different. On a live migration (PE 2025.12.1, 18 November 2026), `/etc/puppetlabs/puppetdb/certificate-allowlist` and `/etc/puppetlabs/console-services/rbac-certificate-allowlist` still listed the old primary after the first Puppet run that followed the purge. `migrate` does not edit them, and how PE builds them has not been checked. Nor has it been checked whether a purged node's revoked certificate can still authenticate against an entry there; an entry for a name would be expected to match any certificate later issued with that name. If you reuse the name of a purged node, or want the old entries gone, check both files.

## What exactly is migrated? 
 
The following table shows the items you can specify and indicates what is included in `migrate`: 
 
| Data or service | Explanation | Used in `migrate` | 
| --------------- | -------------------------------------------------------------------------------------------------------- | ------------------ | 
| `activity` | Activity database | ✅ | 
| `ca ` | CA and ssl certificates | ✅ | 
| `classifier` | Classifier database. Restore merges user-defined node groups rather than overwriting system node groups. | ✅ | 
| `code` | Code directory | | 
| `config` | Configuration files and databases (databases are restored literally) |  | 
| `orchestrator` | Orchestrator database and secrets | ✅ | 
| `puppetdb` | PuppetDB database (including support for XL where puppetdb is running on an external db server) | ✅ | 
| `rbac` | RBAC database and secrets | ✅ | 
