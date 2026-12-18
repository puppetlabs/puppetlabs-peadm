# Add Replica

- [Add Replica](#Add-replica)
  - [Introduction](#Introduction)
  - [Adding a replica to standard and large infrastructures](#Adding-a-replica-to-standard-and-large-infrastructures)
  - [Adding a Replica to extra large infrastructure](#Adding-a-Replica-to-extra-large-infrastructure)
  - [Running the `add_replica` plan](#running-the-add_replica-plan)
    - [The Code Manager files](#the-code-manager-files)
  - [Parameters](#parameters)

## Introduction

The `peadm::add_replica` plan is designed to setup disaster recovery (DR) of a Puppet Enterprise primary server. This is achieved by adding a primary replica to your system. Although this plan doesn't change your PE architecture, adding DR depends on the structure of your current architecture.

In the case of standard and large installations, DR can be achieved by simply utilising this plan and adding the primary replica. In the case of an extra large infrastructure which includes an external DB, a replica DB is also required. This can be done with the `peadm::add_database` plan. For more detail see [Adding External Databases with peadm::add_database](expanding.md#adding-external-databases-with-peadmadd_database).

Please note, to setup a replica you must have Code Manager configured. To learn more about code manager, please see [Puppet Docs](help.puppet.com).

...

## Adding a replica to standard and large infrastructures
Below is an example of the required parameters to add a primary replica. These parameters can be passed in-line or as a params file.

```json
{
  "primary_host":  "pe-core-0.lab1.puppet.vm",
  "replica_host": "pe-replica-0.lab1.puppet.vm"
}
```

## Adding a Replica to extra large infrastructure
In the below example, we already have an external DB and a replica of it. This means that we should pass in the additional parameter of the replica's hostname.

```json
{
  "primary_host":  "pe-xl-core-0.lab1.puppet.vm",
  "compiler_host": "pe-xl-replica-0.lab1.puppet.vm",
  "replica_postgresql_host": "pe-xl-postgresql-replica-0.lab1.puppet.vm"
}
```

## Running the `add_replica` plan

```
bolt plan run peadm::add_replica --params @params.json 
```

The plan performs the following steps:

1. Installs the Puppet agent on the new replica host.
2. Updates classifications with new replica configuration.
3. Provisions the infrastructure with PE.
4. Copies the Code Manager private key and OAuth token files from the primary to the replica ([see below](#the-code-manager-files)).

### The Code Manager files

A promoted replica deploys code with the same private key and OAuth token files that Code Manager uses on the primary. Once the replica is provisioned, enabled and has its Puppet service started, `add_replica` copies these files from the primary:

* the PE Master node group's `r10k_private_key` (the deploy key, which `peadm::install` also writes to a replica it installs);
* every private key and OAuth token file that the Code Manager settings in the primary's last cached catalog name, wherever they are set, such as in Hiera data in the control repo or in `pe.conf`: `git_private_key`, `git_oauth_token`, the `private-key`, `oauth-token` and `github-app-key` of each `git_repositories` entry, and the deprecated `private_key` and `git_settings`. This covers a single control repository and several repositories in `sources`, whether they share a key or each has its own.

Each file is copied once, to the same path on the replica, with mode 0600, owned by `pe-puppet` (which Code Manager runs as), as `peadm::migrate` copies them to a new primary. The plan creates the directory if it doesn't exist (owned by root, mode 0755, so that `pe-puppet` can enter it), and replaces any file already at that path on the replica. On the replica, each file is uploaded into a new directory that only root can enter, given its mode and owner there, and then moved to its path with `mv -fT`, which replaces a symbolic link at that path rather than writing through it; the directory is deleted afterwards. A symbolic link in a directory above the file is still followed, so check that the directories of these files on the replica are not writable by users you do not trust.

Before it copies a file, the plan checks it on the primary with the `peadm::get_code_manager_config` task, as `migrate` does ([Deploy keys and token files](migration/migrating.md#deploy-keys-and-token-files)): its path must be absolute, with no `..` segment or control character, and must not end in `/`; it must not be a symbolic link; and it must be a regular file that is not empty, at most 64 KiB, that `pe-puppet` can read, and that holds a private key or one token. A token file's mode must not let other users read it. These checks keep a setting that names a system file by mistake, such as an SSH host key, from replacing that file on the replica. They check what kind of file it is, not that it is the right one, and the file is copied a little after it is checked, so they do not stop a user who can write the file's directory on the primary from swapping it in between. A file that fails them is not copied: the plan prints a line beginning `WARN  Not copied` that names the setting and why. A private key that any user can read or write, or a token file that any user can write, is copied all the same, with a message beginning `Warning:`.

Without a cached catalog that the task can use (there is none, it is not a catalog or not the primary's, or it has no `puppet_enterprise::profile::master` class), or with one that it cannot read, only the PE Master node group's `r10k_private_key` is copied, and a message beginning `Warning:` says why and what to copy by hand. A catalog that is older than the group's settings, or that may be out of date (older than twice the agent's run interval, or compiled in another environment), is used as it is, with a `Warning:` that says so, and to copy by hand the files that settings changed since then name.

The plan does not copy SSH host keys added by hand to Code Manager's `known_hosts` file, or Code Manager settings in files under Puppet Server's `conf.d` that PE does not manage. Check those on the replica before you promote it.

The replica is complete by the time the copy runs, so no failure that the plan catches fails it: each prints a line beginning `WARN` that names the file, or the settings it could not read, and what to copy by hand, and the plan goes on to the next file. Each file travels through the Bolt project's `downloads/code-manager-key` directory, which the plan first makes readable only by the user running Bolt (mode 0700), and the copy there is deleted afterwards. If that copy cannot be deleted, the plan stops copying, since the next download would fail on it, and names the files it did not copy. If a download fails, or the run is interrupted, check that directory and delete anything left in it. The plan deletes the directory it makes on the replica when it finishes, and prints a `WARN` naming it if that fails; after an interrupted run, delete any `/tmp/peadm-code-manager.*` directory on the replica. The plan never reads a file into a variable, the task it runs returns no setting's value but the paths of the files that settings name, and its messages name those paths, not the files' contents.

The copy is made once, when the plan runs. If you later add or change a private key or OAuth token file on the primary, copy it to the replica too. A replica added with an earlier peadm release has none of these files, except a deploy key that `peadm::install` wrote. Before you promote a replica, check that it has the files that Code Manager uses on the primary, at the same paths, owned by `pe-puppet` with mode 0600.

## Parameters

### `primary_host`

- **Type:** `Peadm::SingleTargetSpec`
- **Description:**  
  The hostname and certname of the PE primary server.

### `replica_host`

- **Type:** `Peadm::SingleTargetSpec`
- **Description:**  
  The hostname and certname of the replica VM.

### `primary_postgresql_host`

- **Type:** `Optional[Peadm::SingleTargetSpec]`
- **Description:**  
  The target specification for the primary PostgreSQL host that the new replica will synchronize with. This is the database server from which the replica will replicate data.

### `token_file`

- **Type:** `Optional[String]`
- **Description:**  
  The Path to token file, only required if located in a non-default location.



## Replica promotion and Replica replacement

Please see the notes on these scenarios in [automated Recovery](automated_recovery.md#recover-from-failed-primary-puppet-server)

When `add_replica` replaces a replica that is still running and reachable, it first disables the old replica's Puppet agent, waits for any Puppet run in progress to finish, and stops its `puppet`, `pxp-agent` and `pe-*` services, so that PE can forget it and drop its replication slots. The old replica is left with its services stopped and its agent disabled (reason: "peadm::add_replica is replacing this replica"). To reuse that host, reinstall it or run `puppet agent --enable` there.

## Known Issue on Puppet Enterprise Version 2021.x

When running the add_replica plan to replace an existing replica in your infrastructure, the old replica will not be removed as expected. Instead, both the old and new primary replicas will be present.

This is a known issue and will be fixed in a future release.