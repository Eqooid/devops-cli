# Project roadmap

**v1.0.0 release candidate.** Publication is pending. The hosted Ubuntu and
Windows jobs passed on candidate commit `91b8a0a`. The owner reported completing
the final live Quick Deploy smoke test. The testing guide records the
available evidence for each claim. [Release verification](developer/testing.md#v100-release-verification)

| Task | Scope | Status |
| --- | --- | --- |
| T14 | Remote System Information | Completed; owner manually verified |
| T15 | Remote Service Management | Completed; owner manually verified |
| T15b | SSH Agent Management and shared authentication preparation | Completed; owner accepted |
| T16 | Remote Log Management | COMPLETE — VERIFIED on Ubuntu by the project owner |
| T17 | Remote Process Management | COMPLETE — VERIFIED; owner confirmed all Ubuntu manual checks on 2026-11-29 |
| T17b | Shared saved SSH profile selector | COMPLETE — VERIFIED with console fixtures and read-only `ubuntu-dev` checks |
| T18 | [Server Health Monitoring](user/server-health.md) | COMPLETE — VERIFIED by the project owner on 2026-11-30 |
| T19 | [Network Diagnostics](user/network-diagnostics.md) | COMPLETE — VERIFIED by the project owner |
| T20 | [Server Security Audit](user/server-security-audit.md) | Implemented checks and sudo retry manually verified by the project owner on 2026-11-30; listener inventory requires a port-independent mode in the T19 collector |
| T22 | [Remote File Transfer](user/file-transfer.md) | COMPLETE — VERIFIED by the project owner on Ubuntu on 2026-12-01 |
| T23 | [Remote Docker Management](user/remote-docker.md) | COMPLETE — VERIFIED by the project owner on 2026-12-02, including the Quick Docker Health Check sudo retry |
| T23a | [Quick Docker Setup](user/remote-docker.md#quick-docker-setup) | Implementation complete. Precheck and cancellation verified live on `ubuntu-dev` on 2026-12-03. Live installation and post-install verification are pending. |
| T23b | [Backup and Recovery Management](T23b-BACKUP-RECOVERY.md) | COMPLETE — VERIFIED on `ubuntu-dev` with disposable files on 2026-12-03. |
| T24 | [Quick Pre-Deployment Check](T24-DEPLOYMENT-READINESS.md) | Fixture verification passed. A later live Quick Deploy run passed the T24 gate. The earlier standalone SSH attempt timed out. [Live rerun](developer/testing.md#t26a-selectable-deployment-rollback) |
| T25 | [Quick Deploy with Docker Compose](T25-QUICK-DEPLOY.md) | Owner accepted. Earlier live runs verified deployment and update. [Release verification](developer/testing.md#v100-release-verification) |
| T25a | [Deployment Profiles for Quick Deploy](user/quick-deploy.md#save-and-reuse-deployment-profiles) | Owner accepted. The implementation record documents a live Nginx v1-to-v2 acceptance run as well as fixtures. [Commit record](https://github.com/Eqooid/devops-cli/commit/effa729) |
| T25b | [Automated Image Preparation for Quick Deploy](user/quick-deploy.md#build-an-image-on-ubuntu) | Regression fixtures passed and the owner confirmed the manual deployment flow. [Commit record](https://github.com/Eqooid/devops-cli/commit/2f82d09) |
| T25c | [Multi-service Compose deployment](user/quick-deploy.md#deploy-several-services-together) | Fixtures passed and the owner confirmed deployment verification. The later T26 run exercised a two-service project over SSH. [Commit record](https://github.com/Eqooid/devops-cli/commit/3d714dd) · [T26 verification](developer/testing.md#t26-post-deployment-verification-and-recovery) |
| T25d | [Read-only project bind mounts and Compose-managed named volumes](user/quick-deploy.md#mount-project-files-and-persist-application-data) | Disposable Ubuntu Docker worker runs verified bind updates, backups, and volume persistence, including a PostgreSQL row after an app update. The dedicated Windows SSH storage walkthrough has no recorded result. [T25d verification](developer/testing.md#t25d-compose-storage) |
| T26 | [Verified Quick Deploy rollback and recovery](user/quick-deploy.md#review-rollback-before-approving-an-update) | Live scripted Windows SSH menus verified automatic rollback after an HTTP 503 update. Worker fixtures exercised bind and volume preservation. [T26 verification](developer/testing.md#t26-post-deployment-verification-and-recovery) |
| T26a | [Selectable deployment rollback and interrupted deploy recovery](user/quick-deploy.md#roll-back-to-a-selected-release) | Live menu and worker runs verified selectable rollback, interrupted-update recovery, and corrected redeployment. Interactive SSH sudo acceptance remains open. [T26a verification](developer/testing.md#t26a-selectable-deployment-rollback) |

See the [T15b implementation report](T15b-SSH-AGENT-MANAGEMENT.md) and the
[T16 implementation report](T16-REMOTE-LOG-MANAGEMENT.md).

See the [T17 implementation and verification report](T17-REMOTE-PROCESS-MANAGEMENT.md).
T17b passed 229 isolated Pester checks and 18 Python worker fixtures. Recursive
Pester discovery reproduced the pre-change result of 6 passed and 16 failed.
