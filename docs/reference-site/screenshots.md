# Reference site: screenshot gallery

**Source:** [cpanelredismanager.com/index.php](https://cpanelredismanager.com/index.php), screenshots section.
The public gallery exposes three cPanel cards and nine WHM cards with accessible names and captions. The images and vendor logos are not copied into this repository.

The 2026-11-29 homepage recheck confirmed the same twelve cards and retained a homepage viewport screenshot. That run did not open the gallery; previous/next/close lightbox controls were exercised in the earlier read-only interaction recorded in the [REA evidence ledger](../rea-evidence.md#evidence-records).

| Area | Gallery card | Workflow described by its caption |
|---|---|---|
| cPanel | Dashboard overview | Service state, endpoint, AUTH controls, memory/database details, and lifecycle actions. |
| cPanel | Instance monitoring | Latency, memory, connections, uptime, command activity, and selectable trend range. |
| cPanel | Configuration and backups | Presets, instance settings, backup creation, and restore. |
| WHM | Server dashboard | Fleet counts, memory/connection totals, backend version, and historical charts. |
| WHM | Account management | Search/filter, per-account state and resource use, and quick actions. |
| WHM | CLI management | Select an account, run Redis CLI commands, and view output. |
| WHM | Backups | Per-account and server-wide backup actions. |
| WHM | Recovery | The opened v2.3.8 gallery image shows a maintenance scan summary and per-account Restart, Rebuild Config, Reset Password, and Fix Permissions controls. Its caption advertises scans, health checks, and recovery actions; it reveals no session-storage target or permission policy. |
| WHM | Global defaults | Default cache settings and update controls. |
| WHM | Security controls | Firewall guidance, local binding visibility, and credential rotation controls. |
| WHM | Package configuration | Package-level availability and cache limits. |
| WHM | Branding controls | White-label name, logo, support link, colors, footer, and cPanel preview. |

The gallery lightbox provides previous, next, and close controls. On 2026-12-03, REA opened the WHM Recovery card and retained screenshot/accessibility evidence (`ev_13bc699bfa2b924e35580da802414ffe0ef9331c594a852d940363ec8b364807`). The image itself displays v2.3.8 and shows a sample maintenance result with account-level recovery controls; it is a gallery image, not an authenticated WHM session. The public documentation and screenshot do not specify the session-storage path or per-component owner/group/mode policy. Vendor images are not copied into the repository. See the [REA evidence ledger](../rea-evidence.md) for capture details.

ORM screenshots are original project assets and previews listed in the [ORM screenshot map](../features/screenshot-map.md). They use synthetic data unless their validation record explicitly says otherwise.
