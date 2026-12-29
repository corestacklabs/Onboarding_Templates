# CoreStack GCP onboarding

One script, `onboard.sh`, onboards a Google Cloud account to CoreStack. It asks a few questions, enables the APIs CoreStack needs, creates a custom role holding only the permissions CoreStack uses, creates one service account with a JSON key, and binds the role.

The older Terraform templates are in `../GCP_Legacy`, unchanged.

## Run it

Run it in Cloud Shell or any shell with `gcloud` (and `bq` and `python3` for billing accounts):

```bash
./onboard.sh
```

The person running the script needs permission to enable APIs, create custom roles, create service accounts and keys, and edit IAM on the target. For billing accounts the same person also needs BigQuery admin and write access to the export bucket, because the scheduled queries run as them (see below).

Prompts, with defaults:

| Prompt | Choices | Default |
|---|---|---|
| Account type | Billing Project, Individual Project, Organization, Folder, Parent Billing Project | Billing Project |
| Assessment type | Read, Read + Write | Read |
| Module | Finops, Cloudops, All | Finops (Billing and Parent Billing accept only Finops or All) |

Follow-up prompts: Billing and Parent Billing ask for the billing account id, the project for the BigQuery transfer, an optional bucket (left empty, a bucket named `corestack-billing-bucket` is created) and the billing export table id (`project.dataset.table`). Individual asks for the project id, Organization for the org id, Folder for the folder id. Organization and Folder also ask for a home project id.

**Export type** is taken from the table name, not asked: `gcp_billing_export_resource_v1_<ID>` is the Detailed usage cost export, `gcp_billing_export_v1_<ID>` is the Standard one, and any other name stops the script. Detailed keeps the `resource` column in the exported data; Standard has neither the `resource` nor the `subscription` column (the only two the queries use that it lacks, per Google's schema pages), so the same queries write them as NULL and the output schema is unchanged. Parent Billing accepts only the Standard export. For a Detailed table the script also checks that the `resource` column exists.

Two optional prompts at the end: **service account name** (default `corestack-auth`) and **custom role name** (default `corestack<Read|Write><Module>`, for example `corestackReadFinops`). Use different names when the same home project is onboarded more than once, for example a billing project and an individual project that are the same project, so each run gets its own service account and role instead of sharing one. A non-default service account name is added to the default key file name.

**Existing scheduled queries and bucket:** for Billing and Parent Billing, choose "They already exist, skip creating them" (or pass `--skip-queries --bucket NAME`). The script then creates no query and no bucket, asks for no table id and no Google consent code, and only grants bucket read, creates the project role and binds it. The bucket must already exist.

**Read vs Write:** Read roles hold least-privilege, low-risk inventory only. Write roles hold every inventory list plus the write permissions, so a Write role has more read permissions than the matching Read role by design.

Every prompt has a flag (`./onboard.sh --help`). `--dry-run` prints every change without making any.

## Permission check

Before creating anything, the script asks Google which of the needed permissions you hold (`testIamPermissions`, so access through groups or custom roles counts). If any is missing it lists where, which permission and which role grants it, and stops with nothing changed.

| Account type | Checked on |
|---|---|
| Every type | Home project: create the service account and key |
| Individual | The project: enable APIs, manage custom roles, edit IAM |
| Billing, Parent Billing | The same on the billing project, plus BigQuery (unless skipping queries) and the bucket or bucket creation |
| Organization | The organization: manage custom roles, edit IAM, list projects and folders |
| Folder | The folder: edit IAM, list projects |

For Organization and Folder runs the individual projects are not checked up front: a project you cannot change is reported at the end and does not stop the others. Dry runs skip the check. `--skip-permission-check` turns it off.

## What it does

- **One service account, one key.** `corestack-auth` is created in a home project (the project itself for Individual, the billing project for Billing, the project you name for Organization and Folder). The key is written to `corestack-<home-project>-key.json` with mode 600 and is never overwritten. Treat it as a secret and hand it to CoreStack over a secure channel.
- **Per project:** enable the module's APIs, create or update the role `corestack<Read|Write><Finops|Cloudops|All>`, check the role holds every listed permission, bind it to the service account.
- **Role:** the script always creates its own custom role in each project (`corestackRead<Module>` or `corestackWrite<Module>`) and never asks for an existing one. If the role already exists from an earlier run, it is updated to the current permission list instead of failing.
- **Organization:** the script creates the permission role once, at the organization (`organizations/<id>/roles/corestack<Read|Write><Module>`), and binds it once on the organization together with the discovery role, so every project below inherits access. Each project only gets its APIs enabled. The service account lives in the home project. The permission role is not created per project. Because access is inherited, a project cannot be excluded and new projects are covered automatically. An org-level custom role is rejected as a whole if any listed permission is not allowed at organization level; the error then names the permission.
- **Folder:** Google does not allow custom roles at folder level, so a folder run creates the role in each project and binds it there.
- **Organization / Folder:** the service account gets a discovery role at the org (a custom role) or folder (the predefined `roles/resourcemanager.folderViewer`, because Google does not allow custom roles at folder level). All projects below it, including nested folders, are onboarded. Projects with billing disabled are skipped with a warning (Organization and Folder runs only) and listed at the end; they are not errors. Inside a project, a failed `enable-apis` step does not stop the role: if only some APIs are blocked (for example by an organization policy), those are listed in the error and the role is still created and bound. If the role itself cannot be created or bound, that project is reported and the run moves on. An error in one project does not stop the others; a table of errors is printed at the end and the exit code is 1.
- **Billing and Parent Billing:** the project steps above, then the bucket is checked (given) or created (blank), the three bucket permissions are granted **on that bucket only**, and the five billing-export queries are created. Output: billing account id, project id, bucket name.

## Layout

```
Read-Permissions/{finops,cloudops,all}/    permissions.txt, apis.txt   read only
Write-Permissions/{finops,cloudops,all}/   permissions.txt, apis.txt   read + write
billing/        bucket-role.txt, apis.txt, queries/
org-folder/     read.txt
lib/            script helpers
```

Permissions are listed by full name in plain text files, one per line; there are no wildcards. The lists are edited by hand, and every permission in them must be used by the product code. The Read directory contains no write permission. Write-Finops adds the full inventory lists but no write permission. Write-Cloudops adds the activity-log and alert resources CoreStack creates.

## Deliberately not included

- **BigQuery for the service account.** No `bigquery.jobs.*` and no `bigquery.tables.getData`. The cost-anomaly policy that would use them is excluded for now, and the BigQuery utilization sync (`process_big_query_data`) therefore does not work for customers onboarded with this script. The billing export queries run as the person running the script, so they stop if that person loses access.
- `storage.objects.create`, all Deployment Manager permissions, retired Cloud IoT, every `*.setLabels`, every `*.delete` other than `monitoring.alertPolicies.delete`, `compute.instances.start/stop`, budget create/update/delete.
- Budget read on the billing account. The script grants no role on the billing account, so CoreStack cannot list budgets for billing accounts onboarded with it.
- Workload Identity Federation. The role for that path will be added later.
- Deletion of topics, sinks, subscriptions and notification channels: no product code deletes them, so the customer removes them by hand.

## Open points for review

- **Folder role.** `roles/resourcemanager.folderViewer` is predefined and may grant more than the four needed permissions (override with `FOLDER_DISCOVERY_ROLE`).
- **Inferred names.** These names (the recommender permissions, the nine GKE object lists, `orgpolicy.policy.get`, `pubsub.topics.attachSubscription` and a few more) were derived from the REST methods and have not been confirmed. Confirm each with `gcloud iam list-testable-permissions //cloudresourcemanager.googleapis.com/projects/<project>`. A permission Google rejects makes role creation fail.
- **TESTING-stage permissions.** `compute.interconnects.list` and `compute.securityPolicies.list` were removed from the lists because Google marks them TESTING (they may disappear). Interconnect and Cloud Armor policy inventory is therefore not collected. If another TESTING permission is ever listed, the script accepts it (`--quiet`) so it never waits for a prompt, and prints a warning naming it.
- **Two recommenders** have no confirmed permission name and are not listed: the billing spend-based commitment recommender and the App Engine cost recommender.
- **Scheduled queries.** `--no_auto_scheduling` is used for the three on-demand queries. This has not been run against a real project.
- **Sensitive permissions**, for peer review: `resourcemanager.projects.getIamPolicy`, `cloudkms.cryptoKeys.getIamPolicy`, `iam.serviceAccountKeys.list`, `storage.hmacKeys.list`, `container.*.list` (workload names and images), `monitoring.timeSeries.list` (billed per series returned), `pubsub.topics.setIamPolicy`, and the creation of notification channels, log sinks and push subscriptions (can send data to an external endpoint).
- If the customer's organization blocks service account key creation (`iam.disableServiceAccountKeyCreation`), the script stops with that error.
