# shared/ — the always-on stack

Resources that must outlive every `terraform destroy` of `../infra`. Apply it
once after `../bootstrap`, and don't destroy it between sessions.

| Resource | Why it lives here, not in `infra/` |
|---|---|
| 10 ECR repositories (8 services, `db-seed`, `smoke`) | CI keeps building and pushing while the cluster is down; a rebuild redeploys the last good images instead of re-uploading them |
| GitHub OIDC provider | One per account; recreating it on every rebuild would break any role that trusts it |
| `robot-shop-ci-image-push` role | What GitHub Actions assumes on `main` to push images. ECR push only — it cannot touch the cluster, the databases or Terraform state |

Costs cents a month: ECR storage only, capped by the lifecycle rules (20 tagged
images per repo; untagged layers expire after 7 days).

## Design decisions

- **Tags are immutable.** An image tag is a commit SHA, so a tag can never point
  at two different images. `build-push.sh` and the release workflow skip a tag
  that already exists instead of failing.
- **No `force_delete`.** Destroying this stack fails while images exist. That is
  intentional: deleting the registry should take a deliberate step.
- **The CI role trusts one subject**, `repo:<owner>/<repo>:ref:refs/heads/main`.
  Pull requests and other branches cannot assume it, so a PR from a fork can
  never push an image.

## Apply

```bash
cp ../infra/backend.hcl backend.hcl            # same bucket, key is set in versions.tf
echo 'github_repository = "owner/repo"' > terraform.tfvars
terraform init -backend-config=backend.hcl
terraform apply
```

Then give the workflow its role (repository variables, not secrets — an ARN is
not a credential):

```bash
gh variable set AWS_REGION --body us-east-1
gh variable set AWS_PUSH_ROLE_ARN --body "$(terraform output -raw ci_push_role_arn)"
```

`imports.tf` adopted the repositories and OIDC provider that `infra/` created
before this stack existed; `infra/` hands them over with `removed` blocks
(`destroy = false`). Both are no-ops on a fresh account.
