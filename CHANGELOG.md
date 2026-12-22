# Changelog

## Unreleased

- **An Nginx service sends old names on** (`redirected_hostnames`): a request
  over TLS for one of these further names of the guest gets a 301 to the
  name of the guest, path and query kept; the other names keep being served
  as the site. Goes live with a config sync.

- **A mail service can use the Let's Encrypt certificate of its guest**
  (`ssl_certbot`): Postfix and Dovecot start with a self-signed certificate
  and get the one certbot keeps for the web server of the guest — at boot,
  after every renewal run and from certbot's hook —, when it names the mail
  server. Needs an Nginx service with Let's Encrypt beside it and the mail
  server's name among the names of the guest. The monitoring warns while
  the server still shows its own certificate.

- **The web answers of a mail service can come from another guest**: an Nginx
  service may name a guest whose mail service it answers for
  (`mail_answers_guest`): the TLS policy and the settings mail programs ask
  for are then written by the deploy and the live sync of that web server,
  and the mail service leads its names there. For names that need a
  certificate of their own while the mail guest's web server keeps the one
  it has. A name the web server's guest carries itself gets no CNAME beside
  its address records any more (the two cannot stand together).

- **The monitoring of a mail service looks at where the mail lies**: critical
  when the mailboxes are not on a volume of their own (`mail_volume`: the
  next deploy of the guest would start without them), a warning when that
  volume has no backups (`mail_backups`). How one mailbox is brought back
  from a backup without rolling the volume back is written down in the
  project notes.
- **A mail service is stricter about what mail carries.** With the filter,
  mail with a file that runs on a double click (`blocked_attachments`, a
  list of extensions with a default; as an attachment or inside an
  archive) is refused and the sender told which kind of file it was. With
  the virus scan, an Office document that carries macros counts towards
  junk (`macro_alert`, on by default), and `extra_signatures` (off by
  default) fetches signatures beyond the official ones (Sanesecurity,
  kept fresh by fangfrisch): what they call malware is refused like a
  virus, their phishing and junk findings count towards junk. The scanner
  no longer forces the refusal itself; `force_actions.conf` refuses what
  is a virus.
- **A mail service looks at the network around it** (three switches, all on
  by default, so a redeploy of an existing mail guest changes it):
  `local_resolver` gives the guest a resolver of its own (unbound) that
  checks DNSSEC and is asked first; the filter asks it alone, so block
  lists answer again where they refused a public resolver. `screening`
  puts Postfix's postscreen in front of port 25: clients that talk before
  the greeting and clients on `screening_lists` are refused before a mail
  process is spent on them. `verify_tls` checks the servers mail is
  delivered to, by DANE (with the resolver) and by the TLS policy of their
  domain (MTA-STS, `postfix-mta-sts-resolver`). The deploy installs the two
  packages where the template has none; both daemons are among the units
  the monitoring watches.
- **The live sync of an Nginx service no longer stops at what certbot
  wrote, and carries the mail answers of its own guest.** Certbot's nginx
  installer writes its certificate lines and redirects into the site
  config of the running guest, so that file never matched its recorded
  hash again and every sync called it edited by hand. The sync now reads
  the file without certbot's lines (`NginxWorker.without_certbot`): equal
  to what would be written, it is unchanged; equal to what was recorded
  (the manifest keeps that under `<path>#certbot` from the next deploy or
  sync on), it is written over; anything else is still an edit. And
  `/etc/nginx/server.d/mail.conf` is in the sync plan where the mail
  service is on the same guest too, not only on another — a changed
  setting of the mail service reaches the web server without a redeploy.
  On a guest deployed before this, a `mail.conf` that differs is
  unrecorded once: sync it with `FORCE=1 FILES=mail.conf`.
- **A mail service can lead mail programs to the login by token and to
  address books and calendars** (`client_token_login`, off by default;
  `groupware_url`, blank by default). With the first, the settings
  Thunderbird asks for name `OAuth2` before the password: a program that
  knows an OAuth provider for the server logs in without a password, any
  other takes the password as before. With the second, each domain gets
  the SRV and TXT records of RFC 6764 (`_carddavs._tcp`, `_caldavs._tcp`,
  `path=`), by which a mail program finds the users' address books and
  calendars from the mail address; no web server of the domain is needed.
- **A mail service can publish a TLS policy and let mail programs find
  their settings** (`tls_policy`: `testing` or `enforce`, off by default;
  `client_setup`, off by default). The policy (MTA-STS) tells other
  servers to deliver over TLS and to this server only; the settings are
  what Thunderbird (autoconfig) and Outlook (autodiscover) ask for by the
  mail address, plus the SRV records of RFC 6186. Both are answered by the
  Nginx service of the same guest (`/etc/nginx/server.d/mail.conf`), which
  has to answer for `mta-sts.<domain>`, `autoconfig.<domain>` and
  `autodiscover.<domain>` with a certificate that names them
  (`Mail#web_hostnames`); the records are published with the others. The
  monitoring fetches each policy once a day the way a sender does and
  warns when it is not served (check `tls_policy`).
- **Mail service counts what other servers report** (`delivery_reports`,
  on by default): DMARC and TLS reports go to addresses of their own
  (`dmarc-reports@`, `tls-reports@` of every domain, published in the
  DMARC record and a new `_smtp._tls` record) and are counted in the
  guest per domain and day: how much mail under a domain passed or
  failed, from which sending addresses, and whether servers could deliver
  to us over TLS. `Mail#delivery_report` reads the sums; the monitoring
  records them. Until now the reports were asked to go to the postmaster.
- **The DMARC policy of a mail service can be set** (`dmarc_policy`:
  `none`, `quarantine` as before, or `reject`).
- **Virus signatures of the mail service may live on a data volume**
  (`/var/lib/clamav`): a deploy then keeps the signatures the updater
  fetched instead of starting with those of the template. A volume that
  comes empty gets the signatures of the template before the scanner
  starts (`clamav-seed.service`), and its owner is set on every boot.
- **Mail service is watched beyond its ports**: the monitoring asks the
  guest for its queue, the units of the service, whether the filter
  answers (mail passes unchecked when it does not), the age of the virus
  signatures and the days its certificate is still good, and records the
  counters as metrics. The guest sends itself a mail every ten minutes
  (`mail-probe`, to a local address, into no mailbox); one that stops
  arriving is an issue. Once a day the address the server sends from is
  looked up the way a receiver does: whether it has the name of the server
  and whether a block list names it (`config.mail_blocklists`).
- **Mail service limits how much a login sends** (`send_limit`, 500
  recipients an hour by default, 0 for none): what goes beyond is turned
  away for the moment, so that a login in the wrong hands cannot send
  without end. Mail from outside is not counted.
- **Mail filter learns from what users move** (`junk_learning`, on by
  default): a mail moved into the Junk folder is shown to the filter as
  junk, one moved out of it (other than into the trash) as wanted. This
  works from every mail program, as it is Dovecot that sees the move.
- **Mail service with the virus scan no longer shows a failed unit**: the
  distribution enables a daily one-shot signature update
  (`clamav-freshclam-once`) beside the updater daemon, which fails while
  the daemon runs. The deploy masks that unit and its timer; the daemon
  goes on updating the signatures.
- **Mail service clears folders of old mail** (`folder_retention`): the
  owner of a mailbox says per folder for how many days it keeps its mail
  (an entry of the metadata of the inbox, see `Mail::RETENTION_ENTRY`); a
  script looks once a day and puts mail that has been in the folder for
  longer into the trash, or deletes it where the folder is the trash, the
  junk folder or below them. Flagged mail stays, and so do drafts and mail
  that waits for its time.
- **Mail sent at a time may ask for notices of delivery and be written on
  behalf of somebody**: the header `Mail::SEND_NOTIFY_HEADER` ("success,
  failure, delay") is passed on as the request it stands for; a mail with
  a `Sender` goes out under that address, which is the one the login has
  to own.
- **Nextcloud web app sends mail through a server of your choice**
  (`smtp_host`, `smtp_port`, `smtp_user`, `smtp_password`, `mail_from`):
  the provisioning sets Nextcloud's SMTP settings, so notifications and
  invitations to events leave from an address of yours. TLS is started on
  the connection, on port 465 it is spoken from the start. Without
  `smtp_host` the mail settings of an installation stay as they are.
- **Mail service** (`:mail`): Postfix and Dovecot from the distribution for
  the mailboxes of `domains` (virtual mailboxes below `/var/vmail`, meant to
  be a data volume). Postfix takes mail on port 25 and from logged-in
  clients on 587 (STARTTLS) and 465 (TLS), who may only send as their own
  address or an alias that leads to them; Dovecot serves IMAP on 993 and
  takes delivery over LMTP. Logins use a password (`set_password`, stored
  as PBKDF2 hash) and, with `oauth2_introspection_url` set, an OAuth 2
  access token (OAUTHBEARER/XOAUTH2) that Dovecot shows to that URL; the
  answer's `oauth2_username_attribute` is the mailbox (`oauth2_ca` for a
  provider behind a private CA). A mailbox without
  password takes tokens only. With `spam_filter` (on by default) rspamd
  checks every message as milter (SPF, DKIM, DMARC, scores; `greylisting`),
  refuses from `spam_reject_score`, marks from `spam_junk_score` — a Sieve
  rule files that into Junk — and signs the mail of logged-in clients with
  the DKIM key of its domain (made and stored by the first deploy).
  What the filter learned lives in its Redis below `/var/lib/redis`, meant
  to be a second data volume. `virus_scan` adds ClamAV, whose finds are
  refused. With `login_ban` (on by default)
  fail2ban shuts an address that fails to log in five times within ten
  minutes out of the mail ports for an hour, longer when it comes back;
  `login_ban_ignored` lists addresses that are never shut out.
  `dns_records` lists
  the MX, SPF, DKIM and DMARC records to publish. Uses the service's
  certificate, else a self-signed one. Needs Dovecot 2.4: Debian 13 guests.
- **Jitsi: own STUN server** (`own_stun_server`, off by default): the
  package's `config.js` sends peer-to-peer connections (a room of two) to
  the Jitsi project's STUN server, which then sees the address of both
  participants. With the option on, the deploy points `p2p.stunServers` at
  the guest's own coturn (`stun_port`) and fails if it finds no entry to
  replace.
- **Ollama service** (`:ollama`): the Ollama model server from the upstream
  release archive (checked against the release's `sha256sum.txt`; the GPU
  runtimes are left out of the template, a container gets no GPU), on
  localhost only, cloud features off. `models` are pulled and
  `custom_models` (name => Modelfile, e.g. a base model with its own system
  prompt) created on every boot by `ollama_models.service`; the models live
  in `/var/lib/ollama/models`, meant to be a data volume. Monitoring warns
  about configured models that are not present.
- **Open WebUI service** (`:open_webui`): the chat front end from PyPI in a
  virtual environment, with the CPU build of PyTorch (PyPI's default is the
  CUDA build with several gigabytes of GPU libraries). Talks to the guest's
  Ollama service, sits behind the guest's nginx (an nginx snippet switches
  proxy buffering off for streamed answers and serves `custom_css` as
  `/static/custom.css`). Optional OIDC login (`oidc_*`; redirect URI
  `https://<external hostname>/oauth/oidc/login/callback`) switches the login
  form and sign-up off; `oidc_allowed_groups`/`oidc_admin_groups` map the
  groups claim to access and administrators, accounts without a group wait
  as `pending`. `webui_name` is shown with Open WebUI's own "(Open WebUI)"
  suffix, whose license restricts changing its branding. Needs Python 3.11
  or 3.12: Debian 12 or Ubuntu 24.04 guests.
- **Nginx: "/" with chosen query parameters to the Passenger app**
  (`passenger_root_query_params`, live-syncable, empty by default): Passenger
  serves "/" from `public/index.html` whatever the query string. With a listed
  parameter (e.g. `author, rest_route`) a `map` on `$args` points the root of
  `location = /` at a directory that does not exist, so Passenger finds no
  page-cache file and hands the request to the app, still as "/". Other
  requests to "/" stay static.
- Nginx drops the `Status` header of Passenger responses (its CGI-style copy
  of the status line) with `Server`, `X-Powered-By` and `X-Runtime`: it told
  dynamic from static paths. No HTTP client reads it.
- `Guest#destroy` stops the guest before anything is removed and keeps the
  guest when that fails; a running container halts its own destroy
  (`throw :abort`). The embedded containers' destroy callbacks ran before the
  guest's `before_destroy :stop`, so a running container stayed on the host
  while the guest left the database.

- **Jitsi login through OpenID Connect** (`oidc_auto_discovery_url`,
  `oidc_client_id`, `oidc_client_secret`, `oidc_scopes`,
  `oidc_token_lifetime`): Jitsi only accepts its own JWTs, so the deploy
  renders a small relying party into the guest (`jitsi-oidc.service`, Python
  standard library only, on the loopback behind Jitsi's nginx site at
  `/oidc/`). It logs the host in at the provider (authorization code with
  PKCE), reads the profile from the userinfo endpoint and returns to the room
  with a Jitsi token. Prosody's main virtual host switches to `token`
  authentication with an app secret drawn anew on every deploy, jicofo to
  `JWT`, config.js gets `tokenAuthUrl`; guests still join running rooms
  anonymously through the guest domain. Register
  `https://<external hostname>/oidc/callback` as redirect URI. Without OIDC the
  secure domain keeps prosody's own accounts.
- **Jitsi lobby for every room** (`lobby_autostart`): a prosody module on the
  conference component opens each room with its lobby on
  (`mod_persistent_lobby` on the main virtual host).
- **Jitsi theme** (`background_svg`, `custom_theme_json`, `custom_css`): a
  dynamic branding file (`static/branding.json`: background color and image,
  Jitsi's `customTheme` palette) and a stylesheet pulled in by
  `plugin.head.html`.
- Jitsi behind the host's NAT: the videobridge gets a static ice4j mapping
  from the guest's private to its external address instead of a STUN lookup,
  coturn the same pair as `external-ip`; the re-point from the build hostname
  now also rewrites `/etc/turnserver.conf`. The component installs `python3`.

- **Custom Forgejo UI theme** (`custom_theme_name`, default `custom`, and
  `custom_theme_css`): the stylesheet goes to
  `<custom path>/public/assets/css/theme-<name>.css` on the root image and
  the theme is listed in `[ui] THEMES` next to Forgejo's built-in ones, so it
  can be the default theme and users can still pick another. Kept to
  overriding Forgejo's CSS variables on top of a built-in theme
  (`@import "./theme-forgejo-auto.css";`), it survives upgrades; selectors
  may not.
- Forgejo: the `forgejo.service` drop-in creates the log root and the data
  directory on the data volume before the chown; the volume shadows the
  template's directories and `forgejo doctor` failed without the log root.
- Forgejo secret scanning on Forgejo 16 and later: `link-hooks.sh` links the
  gitleaks hook once into Forgejo's global hooks
  (`<APP_DATA_PATH>/home/hooks/pre-receive.d`, run by the central pre-receive
  hook for every repository) and removes the per-repository links. Since 16
  new repositories get no `hooks/pre-receive.d`, so the per-repository links
  would have left them unscanned. Before 16 nothing changes.
- **Forgejo release channel** (`forgejo_release_channel`): `lts` (default),
  `current` (newest stable line) or `pinned` (`forgejo_version`). LTS and
  current resolve from `config/forgejo_releases.yml`, checked against
  Codeberg's release list by `rake cloudmodel:components:forgejo_releases`
  (prints the differences, `WRITE=1` rewrites the file; the LTS line is set
  by hand), so a release changes only with the table, never at deploy time.
  Services stored before count as pinned when they carry a release. A saved
  service cannot move to an older line (Forgejo does not run on a database
  migrated by a newer one). The LTS default moves to 15.0.12.
- **Unattended Forgejo and Forgejo runner patch releases**
  (`config.forgejo_unattended`, off by default): every deploy renders
  `/usr/local/sbin/<name>-update` and a nightly timer
  (`config.forgejo_unattended_time`, 02:30 UTC, plus up to 30 minutes) into
  the guest and runs the script once in the new root, so a guest starts on
  the newest patch of its line even from an older template. The script reads
  the release list, downloads the release for the guest's architecture and
  installs it only with a valid signature of the Forgejo release key. At
  night it restarts the service and checks it (Forgejo: `/api/healthz`); if
  the service does not come up, the old binary goes back, the unit fails and
  that release is skipped. Never another line (Forgejo: major.minor, runner:
  major). Pinned releases are left alone.
- Fleet: Google Chrome profiles are no longer read (`chrome_profiles`, off
  by default): Fleet's `google_chrome_profiles` detail query maps a host to
  the e-mail addresses of every local user's Chrome profiles, not only the
  owner's. The provisioning sends a `detail_query_overrides` entry of
  `null`; mappings stored before stay in Fleet's `host_emails` until removed.
- **MySQL service** (`:mysql`) next to MariaDB, with the server distribution
  as a field like the MongoDB service: `mysql_distribution: percona`
  (default) installs Percona Server for MySQL (component
  `percona_server@<series>`), `mysql` MySQL Community from MySQL's own
  repository (component `mysql@<series>`, amd64 only); default series 8.4 LTS, for applications in the same guest (localhost only, root
  over `auth_socket`, an empty data volume at `var/lib/mysql` is initialised
  on the first start, backups by `mysqldump`). Cannot share a guest with
  MariaDB.
- **Percona Server for MongoDB** as a choice of the MongoDB service
  (`mongodb_distribution: percona`, component `percona_server_mongodb@<line>`):
  a drop-in replacement of the same line, so a member switches by a redeploy
  (the data directory is handed to Percona's `mongod` user). The nightly
  `MongodbPatch` knows both package families. Percona publishes no arm64
  packages for Debian 12 (Ubuntu 22.04 has them).
- Percona's repositories share one setup (`PerconaRepository`: packaging key
  pinned by fingerprint, the `telemetry` repository the server packages
  depend on). Usage telemetry to Percona is a switch of each Percona service,
  off by default (server setting and telemetry agent).
- **Fleet service** (`:fleet`): the Fleet device management server (osquery).
  Its database comes from a `:mysql` service in the same guest
  (Fleet's migrations need MySQL 8, MariaDB fails them), Redis from a
  `:redis` service. Fleet creates its database and user, runs
  `fleet prepare db` before every start and provisions administrator, enroll
  secret and SAML settings itself; provisioning token and vulnerability feeds
  live at `var/lib/fleet`. Its usage statistics are a switch of the service,
  off by default. amd64 only (Fleet publishes no arm64 server).
- **Which server exists where**: `config/component_platforms.yml` lists per
  component (MongoDB, Percona Server for MongoDB, MySQL, Percona Server) the
  release lines the vendors publish per guest OS and architecture, read from
  their apt indexes by `rake cloudmodel:components:platforms` (prints the
  differences, `WRITE=1` rewrites the file). The MongoDB and MySQL services
  offer `available_servers` / `server` (`"<distribution>:<line>"`) for forms
  and reject a combination the vendor does not publish — only when it is
  chosen or changed, or the guest's OS changes, so guests from before stay
  editable. Notably: MongoDB publishes no server for Debian 13 (Percona
  Server for MongoDB 8.0 does, amd64 and arm64) and none for arm64 on
  Debian 12; MySQL and Fleet publish amd64 only.
- The MongoDB service defaults to the 8.0 line (was 5.0, which no current
  guest OS has).
- `CloudModel.mongodb_version_path` lists major releases only and ends with
  9.0 instead of 8.2: MongoDB stops patching a minor release once the next
  is out and, before 9.0, a set on a minor can only leave it through every
  later minor, while 8.0 upgrades to 9.0 directly. The FCV step
  (`MongodbReplicationSet#update_feature_compatibility_version!`) now sends
  `confirm: true`, which mongod requires from 7.0 on.
- Nginx reverse proxy (`proxy_conf`) talks HTTP/1.1 to the backend and passes
  the `Upgrade`/`Connection` headers on, so websockets work through it.

## 0.5.0 — ZFS-volume deploys

Guest templates, guest containers and web-image releases moved from image
tarballs to ZFS volumes. This is the first release that changes what lives on
the hosts, so read the migration notes before updating a running cloud.

### What changes on the hosts

- **Templates are ZFS build volumes.** A guest template is built in a dataset
  under `config.build_dataset` (default `guests/build`) and snapshotted as
  `@ready`; a container is a `zfs clone` of that snapshot instead of an LXD
  image. Templates missing on a host are synced from a host that has them, or
  built on the arch's build host.
- **Web images are ZFS artifacts.** A web image is built once per
  (template, arch) in a shared build environment; each guest gets a clone of
  the artifact attached as `releases/<id>` and activated through the `current`
  symlink. Rollback is re-pointing `current`; the newest three clones are kept.
- **Hosts stream volumes to each other.** The first sync between two hosts
  installs a dedicated sync key: a private key under `/root/.ssh/zfs_sync`,
  an entry in root's `authorized_keys` bound with `restrict` to the forced
  command `/usr/local/sbin/zfs-receive-only`, which only accepts
  `zfs receive`, `zfs create -p` and `zfs list` inside the build dataset tree.
  Hosts that cannot be prepared keep the old route through the controller.
  `rake cloudmodel:host:deploy_zfs_sync_key` rolls the key out ahead of time.
  A dataset the target already holds (an earlier web-image artifact with
  release clones on it) receives new versions incrementally from its newest
  snapshot; one without a snapshot in common is moved aside as
  `<dataset>-stale-<ts>` (its clones stay valid) and removed once nothing
  depends on it. A transfer failure surfaces as such instead of triggering
  a rebuild, and a build claim with no state change for three hours is
  treated as abandoned and taken over.
- **Secrets stay out of the console.** `Host#exec` echoes commands into the
  live log, so the Rails master key is written over SFTP instead of through
  a shell command; `Host#exec(quiet: true)` is there for any command that
  has to carry a secret.
- **Controller keys are created on demand.** The controller's host key and the
  sync key pair are generated when first needed (`SshKeyPair`).
- **File ownership uses container ids.** The template-volume clone is
  unshifted when the deploy writes into it (LXD maps it on first start), so
  rendered files are left root-owned and non-root owners (`www`, config
  owners from web app definitions, Solr's user) are set with container ids
  or by name. The old host-range chowns (`100000 + id`) would have landed
  as foreign ids inside the container. The web release clone, attached as a
  raw disk device, is owned through the container's actual idmap base
  (read from LXD); an artifact built for another base is re-owned once.
- The guest's `/etc/hosts` carries `config.additional_hosts`.

### Behaviour changes

- **Web image rollouts to guests on the old layout are refused.** A container
  created from an image keeps its releases as directories in the rootfs; the
  rollout cannot update that in place. The nginx service then shows the state
  `guest_redeploy_required` with the reason, and `force` does not override it.
  One full guest redeploy moves the guest to the volume layout and deploys the
  web image on the way. Every other operation on such a guest (start, stop,
  monitoring, backups, nginx config sync) works unchanged.
- Each container records where its rootfs came from
  (`LxdContainer#rootfs_origin`); containers from before this release are
  probed once via the dataset's ZFS origin.
- The ZFS backup snapshot prefix is configurable
  (`config.backup_snapshot_prefix`, default `cm-bkp-`). Set it to the prefix
  of existing snapshots to keep incremental chains and pruning intact.
- Per-service ZFS volumes can cache metadata only (`primarycache`), and hosts
  can cap the ARC (`zfs_arc_max`).

### Migrating a running cloud

1. Deploy the new version; nothing happens to running guests by itself.
2. `rake cloudmodel:zfs:status` — read-only report: container layout per
   guest, the template a redeploy would clone on each host, web images without
   artifacts. `PROBE=0` skips host access.
3. `rake cloudmodel:migrate:templates_to_zfs` (dry run; `CONFIRM=1` applies) —
   turns the existing template tarballs into build volumes on the build host,
   so no redeploy has to rebuild a template from scratch.
4. `rake cloudmodel:host:prepare_zfs_templates` — makes sure every host has
   the volumes its guests need.
5. Redeploy guests one by one; the first guest of each web image also builds
   that image's artifact. Rollouts to not-yet-migrated guests are refused
   until then.
6. `rake cloudmodel:cleanup:templates` (dry run; `CONFIRM=1` applies) — only
   after the last guest is migrated; it removes the tarballs.

Guests whose component set changed since their template was built (for
example a Java upgrade) have no finished template of their new type; their
redeploy builds one on the guest's own host first. The status report lists
them.

### Also in this release

- Forgejo and Jitsi service components, including OpenID Connect login for
  Forgejo and re-pointing a Jitsi deployment to a new domain.
- Nginx: live config sync with edit detection, request timing metrics, OCSP
  stapling and Passenger pool size per service, `passenger_env_vars`,
  rollback-friendly release cleanup, a start-pre that cannot wedge on a large
  www root.
- Monitoring: live OS/kernel/ZFS/LXD versions and package inventory, Collabora,
  Jitsi and Rake service checks, md recovery/resync parsing.
- Backups: per-subject state tracking and on-demand backup jobs.
- Live console for deploys and template/image builds.
- Polymorphic web app classes are eager-loaded so rake tasks resolve them.
- **Unattended security upgrades** on hosts and guests (`unattended-upgrades`,
  Debian and Ubuntu security suites only, no automatic reboot; hosts never
  update ZFS or the kernel this way). Installed into the core templates,
  re-applied on every host and guest (re)deploy, pushed to running systems with `rake cloudmodel:host:deploy_unattended_upgrades`
  and `rake cloudmodel:guest:deploy_unattended_upgrades`; change reports
  go to `config.admin_email`. `config.unattended_upgrades = false` switches
  it off.
- Three review rounds before the first rollout, each fix with a spec:
  incremental volume sync with moved-aside leftovers, honest multi-arch
  build results, abandoned build claims taken over after three hours while
  live builds keep theirs, resumed template builds keep their volume,
  container-id ownership throughout, chroot mounts dropped before LXD
  attaches a device and the volume re-mounted after, undetachable mounts
  stop the flow, secrets written over SFTP, UTF-8 command output, escaped
  Jitsi/nginx values, config.ssh_key_file honoured everywhere.
- Rust build environments export `RUSTUP_HOME`/`CARGO_HOME` for every shell
  (the rustup proxies found no default toolchain otherwise); command output
  is returned as valid UTF-8; a busy chroot mount is detached lazily on
  cleanup instead of masking the real error.

## 0.4.0

Rails 8 support.

## 0.3.0

Rails 7.2 required.
