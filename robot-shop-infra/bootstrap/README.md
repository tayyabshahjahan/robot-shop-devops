# Terraform Remote State Bootstrap

Creates the S3 bucket and DynamoDB table that hold remote state for the **main
Robot Shop infrastructure project**. This is a standalone, one-time-use
configuration — apply it once, copy the outputs, and then largely forget it.

---

## ⚠️ Read this first

### 1. This must be applied before the main project can `terraform init`

The main project's `backend "s3"` block points at a bucket and a lock table.
Terraform validates that those exist during `init` — it does not create them.
So the ordering is not optional:

```
bootstrap/  terraform apply     ->  creates the bucket + lock table
                                    (this directory, LOCAL state)
        ↓
main project  terraform init    ->  connects to that bucket
                                    (fails with NoSuchBucket if run first)
```

If you run `terraform init` in the main project first, you will get
`Error: Failed to get existing workspaces: ... NoSuchBucket`. That is the
expected symptom of skipping this step, not a broken backend config.

### 2. This directory uses local state — on purpose

There is **no `backend` block** in `main.tf`. This config cannot store its
state remotely, because it is the thing that creates the remote state storage.
That chicken-and-egg problem is why bootstrap configs are always kept separate.

Do not add a backend block here later "for consistency". It would point this
config at the bucket it is responsible for creating, and a future
`terraform destroy` would delete the bucket holding its own state.

### 3. Keep `terraform.tfstate` in this directory safe

The local `terraform.tfstate` written here is the only record of these two
resources. Lose it and Terraform no longer knows the bucket or table exist —
you would have to `terraform import` both back, or hand-manage them forever.

Keep it safe by doing **one** of:

- **Commit it to a private repository** (simplest for this project). The state
  for this config contains only a bucket name, a table name, and ARNs — no
  credentials or secrets. The `.gitignore` here is written to allow it. Verify
  the repo is private before pushing.
- **Store it in a secure location** outside the repo — a password manager
  attachment, an encrypted archive, or an S3 path with restricted access.

Either way: back it up somewhere that is not just this laptop. This state
manages the resources that store **all other state** in the project, so it sits
at the root of the dependency chain.

---

## What gets created

| Resource | Purpose | Notes |
|---|---|---|
| `aws_s3_bucket` | Stores `terraform.tfstate` for the main project | Name is `robot-shop-tfstate-<8 hex chars>` — the random suffix is required because S3 bucket names are globally unique across all AWS accounts |
| `aws_s3_bucket_versioning` | Recovery for corrupted or bad state | Every prior revision is retained; this is the rollback path after a destructive apply |
| `aws_s3_bucket_server_side_encryption_configuration` | Encryption at rest | AES256 (SSE-S3) by default; set `kms_key_arn` for SSE-KMS |
| `aws_s3_bucket_public_access_block` | Blocks all public access | All four switches set explicitly, not inherited from account defaults |
| `aws_s3_bucket_ownership_controls` | Disables ACLs (`BucketOwnerEnforced`) | Removes ACLs as a route to accidental public exposure |
| `aws_s3_bucket_policy` | Denies non-TLS requests | Defence in depth |
| `aws_s3_bucket_lifecycle_configuration` | Expires superseded state versions after 90 days | Bounds storage cost; set `noncurrent_version_retention_days = 0` to keep all versions forever |
| `aws_dynamodb_table` | State locking — prevents two concurrent applies corrupting state | `PAY_PER_REQUEST`, partition key `LockID` (string) |
| `random_id` | Generates the bucket name suffix once | Persisted in state, so the name stays stable across applies |

**Why `LockID` specifically:** that is the exact partition key name the
Terraform S3 backend reads and writes. It is a protocol detail, not a naming
preference — rename it and locking silently stops working.

**Why `PAY_PER_REQUEST`:** the lock table handles a couple of tiny writes per
`terraform apply` and sits idle otherwise. Provisioned capacity would bill a
fixed hourly rate for throughput that is never used.

---

## Usage

### Prerequisites

- Terraform >= 1.5.0
- AWS credentials with permission to create S3 buckets and DynamoDB tables
  (`aws sts get-caller-identity` should succeed)

### Apply

```bash
cd robot-shop-infra/bootstrap

terraform init      # downloads aws + random providers
terraform plan      # expect ~9 resources to add
terraform apply
```

### Then wire up the main project

Get the ready-made backend block:

```bash
terraform output -raw backend_config_snippet
```

which prints something like:

```hcl
terraform {
  backend "s3" {
    bucket = "robot-shop-tfstate-a17f3c9d"
    key    = "infra/terraform.tfstate"
    region = "us-east-1"

    dynamodb_table = "robot-shop-tfstate-lock"

    encrypt = true
  }
}
```

Paste that into the main project's root module, then run `terraform init`
there. Individual values are also available separately:

```bash
terraform output -raw state_bucket_name
terraform output -raw state_lock_table_name
terraform output -raw state_bucket_region
```

On Terraform 1.11 and newer — including the 1.15.8 installed here — `init` will
print a `Warning: Deprecated Parameter` for `dynamodb_table`, suggesting
`use_lockfile` instead. **This is a warning, not an error.** DynamoDB locking is
still fully functional; see the note at the bottom of this file. A warning-free
alternative block is exported as `backend_config_snippet_lockfile`.

The `key` is the path *within* the bucket. Give each environment or component
its own key (`infra/dev/terraform.tfstate`, `infra/prod/terraform.tfstate`) so
they share one bucket without sharing one state file.

`state_bucket_arn` and `state_lock_table_arn` are also exported — you will need
both when writing the IAM policy that lets the CI/CD pipeline role read and
write remote state.

---

## Configuration

All variables have working defaults; `terraform apply` with no arguments is
valid. To override, create a `terraform.tfvars`:

```hcl
aws_region                        = "us-east-1"
project_name                      = "robot-shop"
lock_table_name                   = "robot-shop-tfstate-lock"
noncurrent_version_retention_days = 90
# kms_key_arn = "arn:aws:kms:us-east-1:123456789012:key/..."   # null => AES256
```

`project_name` must be lowercase — S3 bucket names cannot contain uppercase
characters, and the variable validates this rather than letting the AWS API
reject it later.

---

## Teardown

Order matters here too, and in reverse:

1. `terraform destroy` the **main** project first — while its backend still
   works.
2. Empty the state bucket. Versioning means `terraform destroy` cannot delete a
   non-empty bucket, and every retained version counts:
   ```bash
   aws s3api delete-objects --bucket <bucket> \
     --delete "$(aws s3api list-object-versions --bucket <bucket> \
       --query '{Objects: Versions[].{Key:Key,VersionId:VersionId}}')"
   ```
   Repeat for `DeleteMarkers` if any remain.
3. `terraform destroy` in this directory.

Destroying this directory first would strand the main project — its state would
still exist in a deleted bucket's place, with no way to reach it.

---

## Notes

**Optional hardening.** `main.tf` contains commented-out `prevent_destroy`
lifecycle blocks on both the bucket and the table. For anything longer-lived
than a lab, uncomment them — that turns an accidental `terraform destroy` into
an error instead of an outage. They are left off here so end-of-project
teardown does not require editing files first.

**DynamoDB locking vs. native S3 locking.** Terraform 1.10 added native S3
locking via `use_lockfile = true`, which places a lock object in the bucket and
removes the need for a DynamoDB table entirely. From 1.11 onward the
`dynamodb_table` backend argument is deprecated and `init` prints a warning for
it — verified against the 1.15.8 installed on this machine:

```
Warning: Deprecated Parameter
The parameter "dynamodb_table" is deprecated. Use parameter "use_lockfile" instead.
```

It is only a warning; locking behaves exactly as before and the argument is
still accepted. This config uses DynamoDB as specified, which is what most
documentation, tutorials, and tooling still assume. If you would rather silence
the warning and drop the table, use the `backend_config_snippet_lockfile` output
instead — the DynamoDB table then becomes unused and can be removed from
`main.tf`.

**Verification.** This configuration passes `terraform fmt -check`,
`terraform init`, and `terraform validate` against Terraform 1.15.8 with AWS
provider 5.100.0. It has not been `apply`ed — that creates billable resources,
so it is left for you to run.

**Cost.** Effectively negligible: a few KB of S3 storage plus a handful of
DynamoDB on-demand requests per apply. Well inside free-tier limits for a
project of this size.
