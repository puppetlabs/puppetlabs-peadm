# Add Replica

- [Add Replica](#Add-replica)
  - [Introduction](#Introduction)
  - [Adding a replica to standard and large infrastructures](#Adding-a-replica-to-standard-and-large-infrastructures)
  - [Adding a Replica to extra large infrastructure](#Adding-a-Replica-to-extra-large-infrastructure)
  - [Running the `add_replica` plan](#running-the-add_replica-plan)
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
4. Copies the Code Manager deploy key from the primary to the replica, if the primary has one ([see below](#the-code-manager-deploy-key)).

### The Code Manager deploy key

`peadm::install` writes the Code Manager deploy key (the `r10k_private_key` of the PE Master node group) to the replica as well as the primary, and `add_replica` copies it from the primary once the replica is provisioned, enabled and has its Puppet service started. `migrate` runs `add_replica` when it is given a `replica_host`, so a migrated replica gets the key from the new primary the same way. Replicas added with an earlier peadm release did not get the key, and Code Manager deploys over SSH may fail on such a replica after a promotion: check that the file at `r10k_private_key` exists on it before you promote it.

The plan reads the key's path from the primary's PE Master node group with the `peadm::get_code_manager_config` task, and copies that file to the same path on the replica, with the owner, group and mode it has on the primary. It creates the directory if it doesn't exist, and replaces any file already at that path on the replica. The key travels as a file through the Bolt project's `downloads/code-manager-key` directory, which the plan first makes readable only by the user running Bolt (mode 0700), and the copy there is deleted afterwards. If the run is interrupted, or the download fails, check that directory and delete anything left in it. The plan never reads the key into a variable, and neither its messages nor its logs contain the key. They name its path.

The plan prints why it skipped the copy if the primary's PE Master node group has no `r10k_private_key` set, or the file isn't there; `add_replica` finishes as it would without this step. It reads only the node group, so a key set elsewhere, such as in Hiera, is not copied: copy it by hand if there is one. If the node group it read is not named `PE Master`, if it chose between several, or if several groups could be the PE Infrastructure group, it says so first.

A failed copy does not fail the plan: the replica is provisioned and enabled, and running the plan again would provision it a second time. The plan prints a message beginning `WARN` that gives the cause and says which file to copy by hand, from the primary to the replica, with the same owner, group and mode. If the plan could not read the key's path, the message tells you to copy the file yourself if the primary has an `r10k_private_key` set; if the value is not an absolute file path, it tells you to correct the setting first. Do that before you promote the replica. If the key was copied but its copy on the Bolt machine couldn't be deleted, the message names that copy: delete it yourself.

Some failures still fail `add_replica` after it has enabled the replica: an error that Bolt raises itself, for example when it cannot clear its downloads directory, or a failure to start the Puppet service again on the primary, the replica or the replica's PostgreSQL host, which comes before the copy. The key may then not have been copied. Don't run the plan again: start the Puppet service where it failed, check for the key on the replica and copy it by hand as above.

The task that reads the key's path returns the node group's Code Manager settings as sensitive values, which Bolt hides in its output, except with `--stream`, which prints the task's raw output first, including `r10k_remote`. If your r10k remote URL holds a credential, avoid `--stream`.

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