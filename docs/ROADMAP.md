# Project roadmap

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
| T24 | [Quick Pre-Deployment Check](T24-DEPLOYMENT-READINESS.md) | Implemented. Fixture verification passed. Live SSH on `ubuntu-dev` timed out. |
| T25 | [Quick Deploy with Docker Compose](T25-QUICK-DEPLOY.md) | Complete, confirmed by the project owner. |
| T25a | [Deployment Profiles for Quick Deploy](user/quick-deploy.md#save-and-reuse-deployment-profiles) | Complete, confirmed by the project owner. |
| T25b | [Automated Image Preparation for Quick Deploy](user/quick-deploy.md#build-an-image-on-ubuntu) | Implemented with regression fixtures. Live v1 to v2 acceptance awaits owner approval. |
| T25c | [Multi-service Compose deployment](user/quick-deploy.md#deploy-several-services-together) | Implemented. Disposable Ubuntu Docker acceptance pending. |
| T25d | [Read-only project bind mounts and Compose-managed named volumes](user/quick-deploy.md#mount-project-files-and-persist-application-data) | Implemented. Disposable Ubuntu Docker worker acceptance passed. Live Windows SSH menu acceptance pending. |
| T26 | [Verified Quick Deploy rollback and recovery](user/quick-deploy.md#review-rollback-before-approving-an-update) | Implemented. See the [T26 verification status](developer/testing.md#t26-post-deployment-verification-and-recovery). |
| T26a | [Selectable deployment rollback and interrupted deploy recovery](user/quick-deploy.md#roll-back-to-a-selected-release) | Implemented. See the [T26a verification status](developer/testing.md#t26a-selectable-deployment-rollback). |

See the [T15b implementation report](T15b-SSH-AGENT-MANAGEMENT.md) and the
[T16 implementation report](T16-REMOTE-LOG-MANAGEMENT.md).

See the [T17 implementation and verification report](T17-REMOTE-PROCESS-MANAGEMENT.md).
T17b passed 229 isolated Pester checks and 18 Python worker fixtures. Recursive
Pester discovery reproduced the pre-change result of 6 passed and 16 failed.
