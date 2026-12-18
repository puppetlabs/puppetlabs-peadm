# Backup and restore Puppet Enterprise (PE) 

- [Backup and restore Puppet Enterprise (PE)](#backup-and-restore-puppet-enterprise-pe)
  - [Introduction to PEADM backup and restore](#introduction-to-peadm-backup-and-restore)
  - [Using `recovery` backup and restore](#using-recovery-backup-and-restore)
  - [Using `custom` backup and restore](#using-custom-backup-and-restore)
  - [What exactly is backed up and restored?](#what-exactly-is-backed-up-and-restored)
  - [Recovering a primary server when some or all services are not operational](#recovering-a-primary-server-when-some-or-all-services-are-not-operational)
  - [Recovering a non-operational database server in an extra-large installation](#recovering-a-non-operational-database-server-in-an-extra-large-installation)

## Introduction to PEADM backup and restore

If your PE installation is managed by PEADM, you can back up and restore PE using this process:
1. Use the `peadm::backup` plan to create a backup of your primary server.
2. Use the `peadm::restore` plan to restore PE from a `peadm::backup`.

**Important:** If your PE installation is not managed by PEADM, you cannot use the `peadm::backup` and `peadm::restore` plans. For information about converting to a PEADM-managed installation, see [Convert](https://github.com/puppetlabs/puppetlabs-peadm/blob/main/documentation/convert.md).  

You can specify the type of backup or restore plan you want to use. There are two types you choose between:  
-	`recovery`: Use this type to create a full backup of your primary server, including data for all services. The recovery option allows you to restore your primary server and all services (including database services running on external servers) to the exact state they were in at the time of the backup.
-	`custom`: Use this type when you want to back up and restore data for specific services.

The plans also accept `migration` (used by `peadm::migrate`, it backs up and restores what a move to a new primary needs, including the app databases) and, for restore only, `recovery-db` (restores only the PuppetDB database). The `backup` and `restore` options apply only to `custom`.

A `migration` restore runs on the new primary, and its later steps run on the hosts that the cluster configuration names, reaching the primary by its name there. So the plan first checks that this configuration names the target's certname (its `certname` var in the inventory, or its name) as the primary, and that Bolt resolves that name to the target. If `peadm::get_peadm_config` fails on the target, or returns no cluster parameters, the plan loads the configuration saved in the backup, which normally names the old primary; a stale configuration on the target can also name another host. When the configuration does not name the target, or names it by a name Bolt does not resolve to the target, the plan stops with a `peadm/migration-target-mismatch` error before it runs anything on another host, and leaves the backup and its unpacked copy, which hold PE secrets, on the target; delete them if you do not run the restore again.

To fix it, make sure the target is a working primary (installed with `peadm::install`, or converted with `peadm::convert`) whose `peadm::get_peadm_config` names it as the primary, and run the restore again. If a configuration read from the target names another host, and that host is the target's real PE certname, correct the target's `certname` var in the inventory instead. The inventory target must have that certname as its name, or as its `certname` var with the certname also set as its `alias`, spelled exactly as the certname (Bolt names are case-sensitive), so that Bolt reaches it by that name. Give the target by that plain name, not as `user@host` or a URI. With `peadm::migrate`, pass that target as `new_primary_host`; `peadm::migrate` checks that Bolt reaches the new primary by its certname before it backs up or installs anything. If the restore step of `peadm::migrate` still stops with this error, for example because `peadm::get_peadm_config` failed on the new primary, the migration stopped after the PE install on the new primary and before anything was restored. The old primary still runs as before. The backup copies that `peadm::migrate` listed (on the old primary, on this machine and on the new primary) hold PE secrets and are left in place; delete them if you do not run the migration again.

The check covers the primary only. When a primary is rebuilt under the same certname, the backup's configuration names the target and the restore uses it, including its replica and PostgreSQL hosts. The other restore types are not checked: they are expected to restore onto the primary the backup was taken from.

If no type is specified, the default is `recovery`.

**Important**: Except with the `migration` type, when restoring your installation, the hostname of the primary server you are restoring to _must be the same as_ the hostname of the primary server you created the backup from.
You cannot successfully restore your installation if you change the hostname of your primary server during the recovery process.

## Using `recovery` backup and restore

When you run a `recovery` backup plan, the primary server configuration is backed up in full. In the event of a primary server failure, this backup can be used to to restore your primary server and all services (including database services running on external servers) to the exact state they were in at the time of the backup.

### Create a `recovery` backup
Run one of the following commands:
- To create the backup file in the default location, run the `peadm::backup` plan, including the `--targets` option to specify the hostname (FQDN) of your primary server:
```
bolt plan run peadm::backup --targets my.primary.vm backup_type=recovery
```
- Alternatively, because `recovery` is the default type, you can use this simplified command:
```
bolt plan run peadm::backup --targets my.primary.vm
```
- To place the backup file in a custom location, define the `output_directory` parameter. For example:
```
bolt plan run peadm::backup --targets my.primary.vm backup_type=recovery output_directory=/custom_path
```
### Restore your installation from a `recovery` backup
Run the `peadm::restore` plan, including the `--targets` option to specify the hostname (FQDN) of your primary server and defining the `input_file` parameter to specify the path to the backup file you want to use. For example.  
```
bolt plan run peadm::restore --targets my.primary.vm input_file="/tmp/my_backup.tar.gz"
```
**Note**: Restoring from a `recovery` backup restarts any services that are unavailable on the primary server.

## Using `custom` backup and restore
### Create a `custom` backup.
To customize the items you back up, first create a JSON file in which you define the `backup_type` parameter as `custom` and define the `backup` parameter by specifying which items you want to exclude. For example:
```
{
  "backup_type" : "custom",
  "backup": {
    "activity"     : false,
    "ca"           : true,
    "classifier"   : false,
    "code"         : true,
    "config"       : true,
    "orchestrator" : false,
    "puppetdb"     : true,
    "rbac"         : false
  }
}
```

With `backup_type` set to `custom`, options you leave out of the `backup` parameter default to `true`. This includes the options for the app databases that exist for your PE version:

- `inventory` (all versions)
- `hac` (2023.8 and later)
- `patching` (2025.0 and later)
- `infra-assistant` (2025.3 and later)
- `workflow` (2025.6 and later)
- `code-manager`, the `pe-code-manager` database and not the code files, which are the `code` option (2026.0 and later)

The `migration` backup type includes them too. The `recovery` type does not dump them separately.

The list of databases is derived from `peadm::pe_db_names`:

- An option for a database that your PE version does not have, for example `"code-manager": true` on PE 2025.x, is ignored without a warning.
- A database that your PE version has but that is not present on the primary is skipped with a warning.
- On PE builds where the `config` scope of `puppet-backup` already contains the app databases (checked on PE 2026.1.0-rc3), a `custom` backup that keeps `config` selected, which is the default, has them twice, and a restore that selects both loads both, and the separate dump is loaded last and replaces what the `config` scope restored. This is redundant but harmless. A `migration` backup does not select `config` by default, so the dumps described here are what carries these databases. Deselect an app database in `backup` if you do not want its dump.
- If the PE version cannot be determined (the file is missing or empty, or does not start with a version such as `2026.1.0`) and you asked for app databases, the plan warns that they are not dumped separately. With `config` selected, the `config` scope of `puppet-backup` may still contain them.
- The secret keys of `infra-assistant`, `patching` and `workflow` are copied with their dumps, because they encrypt data in those databases and `puppet-backup` does not save them. If a service has no secrets directory on the primary, the backup warns and carries on without them.
- These databases add to the backup size and time. To leave one out, set it to `false`, for example `"hac": false`. The example above does not list them, so it also backs up the app databases.
- `recovery_opts.json` in the backup lists the options that were requested, not which databases were actually dumped, and the backup can contain empty directories for options that were not dumped.
- PEADM reads the PE version from `/opt/puppetlabs/server/pe_build`. A pre-release or CI build string, such as `2026.1.0-rc3-44-g4f2ca9f`, is treated as the release it leads up to (`2026.1.0`), so it gets that release's databases.

When you have created the JSON file specifying your custom backup, run the `peadm::backup` plan, including the `--params` option and specifying the relevant filename (and file path if necessary). For example:  
```
bolt plan run peadm::backup --targets my.primary.vm --params @params.json
```
### Restore custom items
To customize the items you restore, create a JSON file in which you define the `restore_type` parameter as `custom`, define the `restore` parameter by specifying the items you want to exclude, and define the `input_file` parameter by specifying the path to the relevant backup file. For example,
```
{
  "restore_type" : "custom",
  "restore": {
    "activity"     : false,
    "ca"           : true,
    "classifier"   : false,
    "code"         : true,
    "config"       : true,
    "orchestrator" : false,
    "puppetdb"     : true,
    "rbac"         : false
  },
  "input_file" : "/tmp/my_backup.tar.gz"
}
```

As with `backup`, with `restore_type` set to `custom` the options left out of the `restore` parameter default to `true`, including the app database options.

- An app database is restored only if its dump is in the backup and the database exists on the target. The plan checks both before it stops any service, and warns about the selected databases it skips. This also covers a database that the target's PE release has but the backup does not (for example `code-manager`, when migrating a PE 2025 backup to PE 2026) and backups made by older versions of PEADM, which did not contain these dumps and still restore.
- The secret keys saved with the dumps of `infra-assistant`, `patching` and `workflow` are put back with them. If the backup has no keys for a database, or the target has no secrets directory for its service, the restore warns that the restored data may not be readable and carries on.
- For the `custom` and `migration` types the plan reads the PE version from the target's cluster configuration, or from `/opt/puppetlabs/server/pe_build` on the primary if that configuration cannot be read, for example on a freshly rebuilt primary. The configuration saved in the backup describes the source cluster, so its PE version is never used. A pre-release or CI suffix on the target's version is handled as for a backup. If the target's version cannot be determined and app databases are still selected, the plan does not restore them separately and warns about it. With `config` selected, the `config` scope of `puppet-backup` may still restore them.
- A dump from a newer PE release that the target's version has no database for is ignored without a warning.
- The plan stops the console, nginx, pxp-agent, puppetserver, orchestration, puppet and puppetdb services before it restores the databases. (A database-backed CA restore stops puppet and puppetserver earlier.) It also stops the infra-assistant, patching and workflow services, for every restore type: once before it restores anything, and again just before it puts their keys back, since the certs and recovery restores run `puppet infrastructure configure`, which can start them (see the note on secret keys below). If one of them cannot be stopped, the plan fails with a `peadm/app-service-stop-failed` error that gives the reason: at the first stop nothing has been restored yet, so fix the cause and run the restore again; at the second, part of the backup may have been, depending on the restore type and options, but the plan has not put back any service secret keys yet (see the note on secret keys below). If the restore fails between the two stops, only these services are stopped (and, if the plan was restoring a database-backed CA, possibly puppet and puppetserver): fix the cause and run the restore again. If it fails after the console and the other services are stopped and before its own `puppet infrastructure configure` run starts them again, they all stay stopped: run `puppet infrastructure configure --no-recover` and then `puppet agent -t` on the primary to start them, and only then run the restore again, as it uses the console and PuppetDB (a migration, for example, reads the cluster configuration from the console). At the end, the plan warns about any of them that was running before the restore and is not running again, for example one started by hand while PE has it disabled. If it cannot run that check, it warns about that instead and lists the services to check with `systemctl status`.

When you have created the JSON file specifying your custom restore options, run the `peadm::restore` plan, including the `--params` option and specifying the relevant filename (and file path if necessary). For example:
```
bolt plan run peadm::restore --targets my.primary.vm --params @params.json
```

## What exactly is backed up and restored?

The following table shows the items you can specify and indicates what is included in `recovery`:

| Data or service | Explanation                                                                                              | Used in `recovery` |
| --------------- | -------------------------------------------------------------------------------------------------------- | ------------------ |
| `activity `     | Activity database                                                                                        |                    |
| `ca `           | CA and ssl certificates                                                                                  | ✅                  |
| `classifier`    | Classifier database. Restore merges user-defined node groups rather than overwriting system node groups. |                    |
| `code`          | Code directory                                                                                           | ✅                  |
| `config`        | Configuration files and databases (databases are restored literally)                                     | ✅                  |
| `orchestrator ` | Orchestrator database and secrets                                                                        |                    |
| `puppetdb`      | PuppetDB database (including support for XL where puppetdb is running on an external db server)          | ✅                  |
| `rbac`          | RBAC database and secrets                                                                                |                    |
| `inventory`     | Inventory database                                                                                       |                    |
| `hac`           | HAC database (PE 2023.8 and later)                                                                       |                    |
| `patching`      | Patching database and secret keys (PE 2025.0 and later)                                                  |                    |
| `infra-assistant` | Infra assistant database and secret keys (PE 2025.3 and later)                                         |                    |
| `workflow`      | Workflow database and secret keys (PE 2025.6 and later)                                                  |                    |
| `code-manager`  | Code Manager database (PE 2026.0 and later)                                                              |                    |

The app databases (`inventory` to `code-manager`) are only used by the `custom` and `migration` types. See the sections above.

**Note**: The PEADM backup and restore plans utilize the `puppet-backup` tool for backing up and restoring `ca`, `code` and `config`. For `config`, the data backed up includes the `activity`, `classifier`, `orchestrator`, and `rbac` databases. On some PE builds it also includes the app databases (see the custom backup notes above). To check a build, list the `*.bin` files in the `config` tarball made by `puppet-backup create --scope=config`.

**Note**: `puppet-backup` does not include the secret keys used to encrypt sensitive data in those databases. A `recovery` backup therefore also copies the `/etc/puppetlabs/<service>/conf.d/secrets` directories of `console-services`, `orchestration-services`, `infra-assistant`, `patching-service` and `workflow-service`, and a `recovery` restore puts them back. The `custom` and `migration` types copy the keys of `infra-assistant`, `patching` and `workflow` with their databases. Without them, a restore onto a rebuilt primary cannot decrypt that data. The `infra-assistant`, `patching-service` and `workflow-service` services load their keys only when they start, so every restore type stops them, where they are installed, before it puts keys back. They are started again (if enabled) with the keys then on disk: by the `puppet infrastructure configure --no-recover` run near the end of the restore if the primary's local configuration already enables them, otherwise (for example on a new primary in a migration) by the Puppet run that ends the restore. Backups taken with older PEADM versions do not contain these keys; back them up separately.

**Note:** The output for the `peadm::backup` plan differs from the output that is returned when you manually run the [`puppet-backup create` command](https://puppet.com/docs/pe/latest/backing_up_and_restoring_pe.html#back_up_pe_infrastructure).

## Recovering a primary server when some or all services are not operational

**Important**: To complete the recovery process outlined here, you must have a recovery backup of your primary server.

If you cannot run the `recovery` restore plan directly because your primary server is not operational, you can use the following process to restore PE:
1. On the node hosting the affected primary server, uninstall and reinstall PE, ensuring that you re-install the same PE version. Optionally, you can use the `peadm::reinstall_pe` task as follows:
    ```
    bolt task run peadm::reinstall_pe --targets my.primary.vm uninstall=true version=2023.5.0
    ```
1. Perform a `recovery` restore of your primary server, specifying the backup file that you want to use. For example:
    ```
    bolt plan run peadm::restore --targets my.primary.vm input_file="/tmp/my_backup.tar.gz" restore_type=recovery
    ```

## Recovering a non-operational database server in an extra-large installation

**Important**: To complete the recovery process outlined here, you must have a recovery backup of your primary server.

When your primary database server is not operational, you might not be able to use the `recovery` restore directly because the puppetdb database service will not be operational. In this case, follow the steps below to restore your primary database:

1. Reinstall Puppet Enterprise on the affected database server and reconfigure and re-sign its certificate. Make sure you are installing the same PE version as your current primary server was running.
To do this, use the plan `peadm::util::init_db_server` as follows:
    ```
    bolt plan run peadm::util::init_db_server db_host=my.primary_db.vm pe_version=2023.5.0 install_pe=true pe_platform=el-8-x86_64
    ```

    This plan performs the following tasks:

     1. Cleans the current certificate for the database server from the primary server.
     1. Requests a new certificate for the database server with the right extensions (`peadm_role = puppet/puppetdb-database`, `peadm_availability_group=A`).
     1. Stops the puppetdb service on the compilers.
     1. Prepares a `pe.conf` file on the database server for database installation
     1. Installs PE on the database server using the generated `pe.conf` file.
     1. Configures the database as the primary puppetdb database in the XL installation.
     1. Runs puppet on the compilers to allow puppetdb on the compilers to be reconfigured with the new primary database server.
     1. Starts the puppetdb service on the compilers.
     1. Restarts the puppetserver service on the compilers.

1. Perform a `recovery-db` restore of your database server, specifying the backup file that you want to use. For example:
    ```
    bolt plan run peadm::restore --targets my.primary.vm input_file="/tmp/my_backup.tar.gz" restore_type=recovery-db
    ```
   **Important**: You must use the `restore_type=recovery-db` parameter to recover the database server.
   
   **Important**: You must specify the primary server host node (not the database server host node) as the target for the restore plan.
