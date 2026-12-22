# CloudModel

Open-source Rails engine gem (MIT license) providing ActiveModel representations for cloud infrastructure management. Manages hosts (physical/virtual servers), guests (LXD containers), services, components, and templates.

**This is an open-source project. Do not add `Co-Authored-By` lines to commits.**

## Tech Stack

- **Ruby 3.4.13** / **Rails ~> 8.0** (engine, not a standalone app)
- **MongoDB** via Mongoid (>= 7.1.2)
- **License:** MIT
- **GitHub:** `cloudmodel/cloudmodel`

Native extensions the engine itself does not force on the host application: the SSH reachability check is a `Socket.tcp` connect (no net-ping, whose cap2 needs libcap headers), and the MariaDB status check loads `mysql2` only when the host application has it in its bundle (otherwise the `mysql2_missing` check fires). A host application that runs MariaDB services adds `gem 'mysql2'` itself.

## Running Tests

```bash
bundle exec rspec                                          # Full suite
bundle exec rspec spec/models/cloud_model/guest_spec.rb    # Single file
```

MongoDB must be running. Tests use `Mongoid.purge!` before each example — no manual DB cleanup needed. There is **no MCP test runner** for this project — run rspec directly.

CI: GitHub Actions (`.github/workflows/rspec.yml`) — push/PR to `master`, Ruby from `.ruby-version`, MongoDB via Docker.

## Project Structure

```
app/models/cloud_model/
  mixins/             # Shared behaviors (ENumFields, HasIssues, AcceptSizeStrings, ...)
  services/           # Embedded service models (Nginx, MongoDB, Redis, SSH, ...)
  components/         # Software component models (Ruby, PHP, Java, Rust, ...)
  workers/            # Business logic executing on remote hosts via SSH
    services/         # Per-service workers (write_config, auto_start)
    components/       # Per-component workers
  web_apps/           # Web app types (Nextcloud, WordPress, ...)
  notifiers/          # Monitoring notifiers (Slack, Log)
  monitoring/         # Health check implementations (in lib/)

app/views/cloud_model/guest/etc/  # ERB templates rendered to remote hosts
spec/                              # RSpec tests
spec/factories/                    # Miniskirt factories (NOT FactoryBot)
spec/support/matchers/             # Custom matchers (enum)
```

## Key Model Relationships

```
Host
└── has_many :guests

Guest (LXD container)
├── belongs_to :host
├── embeds_many :services        # SSH, Nginx, PHP-FPM, MongoDB, Redis, ...
├── embeds_many :lxd_containers
└── embeds_many :lxd_custom_volumes

Services::Base (abstract, embedded in Guest)
└── concrete types registered in Services::Base.service_types

Workers::BaseWorker → HostWorker / GuestWorker
Workers::Services::BaseWorker → per-service workers
Workers::TemplateWorker → HostTemplateWorker / GuestTemplateWorker
```

## Testing Patterns

### Factories (Miniskirt)

Uses **Miniskirt**, not FactoryBot. Syntax: `Factory(:host)` or `Factory.build(:host)`.

### Mongoid Matchers

```ruby
it { expect(subject).to belong_to(:host).of_type CloudModel::Host }
it { expect(subject).to embed_many(:services).of_type CloudModel::Services::Base }
it { expect(subject).to have_field(:name).of_type(String) }
it { expect(subject).to have_enum(:deploy_state).with_values(pending: 0x00, ...) }
```

### Worker Specs — Common Pitfalls

**Embedded relations:** Mongoid embedded models (services embedded in Guest) cannot have doubles assigned via setter (`subject.guest = guest` triggers `.relations`). Use `allow(subject).to receive(:guest).and_return(guest)` instead.

**`$?` is frozen** (Ruby 3.4): Cannot mock `Process::Status`. When testing methods that use backticks + `$?`, stub the backtick to run a real command that sets `$?`:
```ruby
allow(subject).to receive(:`) { `true`; 'expected output' }
```

**`render_to_remote`** translates dots to underscores in template names (via `translate_template_name`). When stubbing `render`, match the original template name (with dots), not the translated name.

**`build_path` trailing slash:** Template workers return paths like `/cloud/build/host/#{id}/` with a trailing slash. String interpolation `"#{build_path}/etc/..."` produces `//` in paths — this is harmless on Unix. Match the double slash in test expectations.

**`model.class` on doubles:** `auto_start` calls `@model.class.model_name.human`. Verified doubles (`double CloudModel::Services::Foo`) return `RSpec::Mocks::Double` for `.class`. Fix: `double('Foo', class: CloudModel::Services::Foo)`.

### Adding Tests for Services

Most service workers follow the same pattern:

1. **`write_config`** — renders templates to the container via `render_to_remote`/`render_to_guest`
2. **`auto_start`** — creates systemd symlink + optional restart drop-in

Stub the standard dependencies in a `before` block:
```ruby
let(:host) { double CloudModel::Host }
let(:guest) { double CloudModel::Guest, host: host, deploy_path: '/var/lib/lxc/test/rootfs' }
let(:lxc) { double CloudModel::LxdContainer, guest: guest, name: 'test-container' }
let(:model) { double 'ServiceModel', class: CloudModel::Services::MyService }
subject { CloudModel::Workers::Services::MyServiceWorker.new lxc, model }

before do
  allow(host).to receive(:exec)
  allow(host).to receive(:exec!)
  allow(host).to receive(:sftp).and_return(double('sftp'))
  allow(subject).to receive(:comment_sub_step)
  allow(subject).to receive(:mkdir_p)
  allow(subject).to receive(:render_to_remote)
end
```

## Patterns & Conventions

### Enum Fields

Custom hex-keyed enum via `CloudModel::Mixins::ENumFields`:

```ruby
enum_field :deploy_state, {
  0x00 => :pending,
  0x01 => :running,
  0xf0 => :finished,
  0xf1 => :failed,
  0xff => :not_started
}, default: :not_started
```

### Workers

Workers execute on remote hosts via Net::SSH/SFTP. They render ERB templates and push them over SSH:

```ruby
class MyServiceWorker < CloudModel::Workers::Services::BaseWorker
  def write_config
    render_to_remote('cloud_model/guest/etc/my_service/config',
                     '/etc/my_service/config', 0644, guest: @guest, model: @model)
  end
end
```

### Ruby on guests

Guests do not carry a Ruby in their template. The releases live in one ZFS dataset per (os, arch) on every host (`CloudModel::RubyRelease`: `guests/ruby/<os>-<arch>` at `/cloud/ruby/<os>-<arch>`, one directory per release, built from the checked tarball on the build host by `Workers::RubyBuildWorker` with `--prefix=/opt/ruby/ruby-<version> --enable-load-relative`, sent host to host as the snapshot `@ruby-<version>`). A guest whose services name a Ruby line (`Guest#ruby_lines_needed`: `Services::Nginx#passenger_ruby_version`, a web image's `ruby_version`, `ruby@<line>` components, or the guest's own `ruby_lines` for CI/build guests) gets the dataset attached read-only at `/opt/ruby` and the layout of `Workers::Mixins::RubyLayout`: shims under `/usr/local/ruby/bin` that pick the release per working directory (`.ruby-version`, `RUBY_VERSION`, else `/etc/ruby-version`; a line resolves to its newest release, a missing patch level to its line) and a writable gem home per line under `/var/lib/gems/<abi>`, plus `/usr/local/ruby/current` for one fixed path. Passenger (`conf.d/mod-http-passenger.conf`) and the systemd units run through the shims; template and web image builds get the dataset bind-mounted into the chroot. `CloudModel.config.ruby_version` is the release that is built when a line nobody has built yet is asked for. `CloudModel::RubyReleasePatch` (`rake cloudmodel:ruby:patch`, dry run unless `CONFIRM=1`; nightly from `backup_all` when `CloudModel.config.ruby_unattended` is on) follows the release index: it builds and syncs a newer release of a line in use, then — hosts in parallel, the guests of a host one after the other — points `current` at it and restarts Passenger apps and job units; pinned guests stay. `CloudModel::RubyPatch` (`rake cloudmodel:guest:patch_ruby`) still serves guests on older templates that run RVM.

### Visitor statistics from the access log

An Nginx service with `access_statistics` on is counted by the monitoring: `NginxChecks#check` calls `Services::Nginx#collect_access_statistics!` once the last count is an hour old (`rake cloudmodel:guest:collect_access_statistics`, `FULL=1`, `GUEST_ID=` by hand). It reads the access log from the guest quietly (the lines hold addresses), `AccessLog.parse` turns it into requests (the glued format the `main` log_format writes today, and combined), and `AccessLog::Analysis` counts each day: visits (one address with one browser a day that loads a page and its assets), pages, sources, countries (`AccessLog::CountryDatabase`, the Debian country files of the machine or the guest, looked up locally), crawlers, 404s, and the clients of the service's traps (`access_trap_paths`, `access_trap_params`) apart from everything else.

Two collections: `AccessStatistic` (one per service and day, kept for good, sums only — never an address or a user agent) and `AccessProbe` (the trap clients with their address, dropped by a TTL index `config.access_probe_retention` after their day, 14 days by default). Showing them is the host application's part.

### Names of a web server

An Nginx service answers under the guest's name and all its further names alike (`server_name` only with Let's Encrypt, which asks for one certificate that holds them all). `redirected_hostnames` lists further names the site no longer has: the TLS server block sends a request for one on to the guest's name (`if ($host = …) { return 301 … }`, before any location, so nothing else is served under that name). Plain http is left alone — with `ssl_enforce` it goes to the guest's name anyway, and the ACME challenge has to be answered under every name. Names go into the configuration as written, so the validation takes host names only, and only further names of the guest. Never list a name something else is fetched under without following redirects (`mta-sts.<domain>`).

### DNS records of services

A service says what the DNS has to hold beyond the address of its guest in `dns_records` (`:name`, `:type`, `:value`; the mail service its MX, SPF, DKIM and DMARC records and an SPF record for the host name it greets with). The deploy step "Publish DNS records" hands them to the publishers registered in `CloudModel::DnsRecords.publishers` (`lib/cloud_model/dns_records.rb`) — a DNS provider plugin registers one, the engine writes no DNS itself — and remembers what was written in `Guest#published_dns_records`, so a record no service asks for any more is taken out again, as are all of them when the guest is destroyed. A provider that refuses does not fail the deploy; `rake cloudmodel:guest:publish_dns_records` (`GUEST_ID=`, all guests without) repeats it and fails loudly.

### Mail directory

A mail service with a `directory_url` takes its mailboxes from somewhere else than its own fields: the deploy puts `/usr/local/sbin/mail-directory-sync` (Python, standard library only) with a timer into the guest, which fetches the directory every five minutes with the service's `directory_token` as bearer (the other side gets `directory_token_digest`, never the token) and writes Dovecot's user file and Postfix's tables from it, on top of the fixed lists the deploy renders to `/etc/mail/directory/base`. The export is `{"version":1,"mailboxes":[{"address","owners":[…],"addresses":[…]}],"aliases":[{"address","targets":[…]}]}`: an owner is a login identity (what a token login presents) that is led into the mailbox, a mailbox's own address is a login only where the fixed lists give it a password. The script takes nothing on trust — addresses are checked, foreign domains and entries of the fixed lists are left out — keeps the last good export on the mailbox volume for when the directory is down or the guest boots without it, and refuses an export that lost more than half of its entries until `touch /var/vmail/.mail-directory/accept-next`. A mailbox that is no longer exported loses its logins and its address; its mail stays on the volume.

The export may also carry `"app_passwords":[{"login","hashes":[…]}]`: salted PBKDF2 hashes in Dovecot's notation that a login of the directory (never one of the fixed lists) may log in with besides its token, for mail programs that know no token login. Dovecot has one password per name and file, so there are `Mail::APP_PASSWORD_SLOTS` password files (`/etc/dovecot/app-passwords.<n>`), asked one after the other before the user file; the n-th hash of a login goes into the n-th file. The script takes only what is such a hash and never logs one; the last good export, which holds them, is readable by root only.

A mailbox of the export may name `"members":[…]`: logins that open it beside their own mailbox. Dovecot shows it to them as `shared/<address>` and below (`Mail::SHARED_PREFIX`, a shared namespace with the ACL plugin, there whenever a directory is); the script writes the rights (`dovecot-acl` in the inbox and in every folder that has such a file, since a folder a member makes gets rights of its own) and the list of who sees which mailbox (`Mail::SHARED_MAP_FILE`), and adds the members to those who may send under the addresses of the mailbox. A member has a mailbox of its own and is no owner; the right to hand rights on is never given, and no client sets rights (`imap_acl` stays off). A token login cannot be led into a second mailbox by name: Dovecot compares the whole name with the token's.

A mail service with a `mailbox_quota` (bytes, or a string with a unit; empty counts nothing) limits how much mail a mailbox holds: Dovecot counts it (`quota` with the `count` driver, shown to mail programs by `imap_quota`), the trash may hold a tenth more, and Postfix asks Dovecot's `quota-status` service before it takes a mail, so that a full mailbox refuses at the door (`quota_status_nouser = DUNNO`: an alias is Postfix's to judge). A mailbox of the export may name a size of its own (`"quota"`, bytes, 0 for no limit); the script writes it as `userdb_quota_storage_size` on the line of the mailbox and of every owner, and only where the service counts sizes at all.

A mail service with `full_text_search` keeps an index of words per folder (Dovecot's `fts` with `fts_flatcurve`, package `dovecot-flatcurve`, installed by the deploy where the template has none): it follows the mail as it comes in, except junk and the trash, and a search in the text of mail asks it instead of reading every mail. Such a search finds words and beginnings of words, no longer letters inside a word; case and accents make no difference, and nothing is stemmed (`language_tokenizers` has to be named: Dovecot has none by default, and without one it keeps no index and writes an error with every access to a mailbox).

A mail service with `deferred_mail` lets mail be put aside until a time. The contract with whatever puts it aside (a webmailer, over IMAP): the mail is moved into the folder `Mail::DUE_FOLDER` ("Snoozed", made by Dovecot), and the time is written as METADATA of that folder, entry `Mail::DUE_ENTRY` plus `/<uid of the mail there>`, value a UTC time like `2026-12-24T08:00:00Z` (`imap_metadata` is on for this; the values lie next to the mail in `~/dovecot-attributes` and are not counted by the quota). `/usr/local/sbin/mail-due` (Python, standard library only, a timer every minute) looks through all mailboxes and puts what is due back into the inbox as a new mail — unread, its bytes and other flags kept, the arrival time now, so it stands on top in every mail program. It works through `doveadm` only, never in the files of a mailbox. A mail in the folder without a time comes back after `Mail::DUE_GRACE` seconds, so does one whose time cannot be read; the mail is saved before it is taken out, so a crash in between shows it twice and never loses it; a full mailbox keeps the mail waiting and the unit fails. The script prints numbers only. Its spec runs it against a stand-in for doveadm that answers in the forms checked on a Dovecot 2.4.1.

The same script sends mail at a time. The contract: the finished mail lies in the folder `Mail::SEND_FOLDER` ("Scheduled") and names its time in the header `Mail::SEND_HEADER` (a UTC time as above). When the time has come the script hands the mail to Postfix (`sendmail -t -i -f <its sender>`: the recipients are those of its head, Bcc included) without that header and with the date of now, and puts a read copy into `Sent`. The sender has to be one address that a name of the mailbox may send under, asked of the table Postfix itself judges logins by (`sender_login`). No mail goes twice: a journal on the mailbox volume (`Mail::SEND_JOURNAL`, one file per mail, named by a digest of its GUID) says `sending` before the hand-over and `sent` after it, and a mail found as `sending` was interrupted in between — nobody knows whether it went, so it is not tried again. Such a mail goes to `Drafts` with a note in the inbox, as does one with another sender, with `Resent-` headers or no recipient, without a readable time (after the grace), or more than `Mail::SEND_OVERDUE` seconds late (a mailbox restored from a backup sends no old mail). A mail Postfix does not take stays and is tried again; taking it back means taking it out of the folder.

Two things ride along with a mail that is sent at a time. A header `Mail::SEND_NOTIFY_HEADER` (`success`, `failure`, `delay`, separated by commas; anything else is dropped) asks for notices of delivery: the script takes it out and hands it on as `sendmail -N`, which is what a client asks for with `NOTIFY=` when it hands a mail in itself. And a mail that names a `Sender` beside its `From` (written on behalf of somebody) goes out under the Sender: that is then the one address the login has to own, and what stands in `From` is checked no more than Postfix checks it for a mail a client hands in — who may write on whose behalf is the business of whatever writes the mail.

A mail service with `folder_retention` lets the owner of a mailbox say how long a folder keeps its mail. The contract: an entry of the METADATA of the inbox, `Mail::RETENTION_ENTRY` plus `/<the UTF-8 bytes of the folder's name as lowercase hex>`, value a number of days (1 to `Mail::RETENTION_MAX_DAYS`); `imap_metadata` is on for this as for `deferred_mail` (`Mail#metadata?`). `/usr/local/sbin/mail-retention` (Python, standard library only, a timer once a day, `Persistent`) reads all entries with one call and, per folder, moves mail that has been there for longer (`savedbefore`: the time in the folder, not the date of the mail, so a mail just filed is not gone the next morning) into `Trash`; in `Mail::RETENTION_FINAL_FOLDERS` and below it deletes instead. Flagged mail stays (`unflagged`), `Mail::RETENTION_KEPT_FOLDERS` and what lies below them are never cleared: drafts, the two folders of `deferred_mail`, and the shared mailboxes a member opens (their mail is not the member's to clear and would land in the member's own trash). An entry nobody can read (no hex, no UTF-8, a name with `*` or `%` or a leading `-`, days out of range) is taken out, as is that of a folder Dovecot says is not there (status 68); when Dovecot cannot tell, the entry stays and the unit fails. The script prints numbers only. Checked on a Dovecot 2.4: `move`/`expunge` with `savedbefore <n>d unflagged`, `mailbox status` ending 68 for a missing folder (`mailbox list` names a folder whether or not it is there).

A mail service with a `notice_url` says when mail came, for whoever wants to tell a user who has no mail program open (a webmailer with push notices). Dovecot's `push_notification` plugin runs `Mail::NOTICE_SCRIPT` (Lua, its own driver: the ready-made `ox` driver always sends sender, subject and a snippet) after a delivery over LMTP and sends `POST <notice_url>` with `Authorization: Bearer <notice_token>` (the other side gets `notice_token_digest`; the token lies in `Mail::NOTICE_TOKEN_FILE`, readable by the user that delivers) and the body `{"mailbox": "<address>", "folder": "<folder>"}` — nothing of the mail. Mail that went into `Mail::NOTICE_QUIET_FOLDERS` (junk, trash, drafts, sent, the two folders of `deferred_mail`) tells nobody. The answer changes nothing about the delivery; an endpoint that does not answer holds each delivery up for `Mail::NOTICE_TIMEOUT` seconds (tried on a Dovecot 2.4.1: the HTTP client of its Lua takes `request_timeout` and `request_max_attempts`, not `timeout`), one that is not there costs nothing. Mail that `mail-due` brings back does not pass LMTP and tells nobody.

The monitoring of a mail service (`Services::MailMonitoring`, `Monitoring::Services::MailChecks`) asks the guest with one command (`STATUS_SCRIPT`, numbers and unit names only): mail in the queue and waiting for another try, the units of the service (`Mail#units`), whether rspamd answers (`milter_default_action = accept`: a filter that is down lets mail pass unchecked and unsigned, which nothing else would show), the age of the newest ClamAV signature file, the days left of the certificate in the guest, and the age of the delivery probe. The probe is `/usr/local/sbin/mail-probe` with a timer: `send` hands a mail to `mail-probe@localhost` through `sendmail` (pickup, cleanup, the filter, the queue manager), the alias of that name pipes it to `received`, which touches a file as nobody; it passes neither port 25 nor Dovecot, whose ports the monitoring probes from outside. A guest deployed before all this answers what it can and the rest is not checked. Once a day (`reputation_due?`) the monitoring looks up the sending address (the guest's external address, none behind a `relay_host`): its name, whether that is the name the server greets with and leads back, and `config.mail_blocklists`; an answer in 127.255.255.0/24 is a list refusing the asker, not a listing.

The signatures of the virus scan (`Mail::SIGNATURE_DIR`) are meant to be a data volume like the mailboxes and the filter's Redis: without one every deploy starts with the signatures the template was built with. `clamav-daemon` does not start without signatures and a new volume is empty, so the deploy keeps the template's signatures as hard links in `Mail::SIGNATURE_SEED_DIR` and `clamav-seed.service` copies them in before the scanner starts, only where there are none (`ConditionPathExistsGlob=!…/*.c[vl]d`); tmpfiles hands the directory to `clamav` on every boot.

Reports of other servers (`delivery_reports`): the DMARC record of a domain asks for aggregate reports at `dmarc-reports@<domain>` and a `_smtp._tls` record for TLS reports at `tls-reports@<domain>` (`Mail#report_addresses`; no mailbox or alias may have these names). Postfix leads both to the local name `Mail::REPORTS_ALIAS`, whose alias pipes the mail to `/usr/local/sbin/mail-reports receive` (Python, standard library only, run as nobody). The script takes the report out of the mail (plain, zip or gzip, sizes limited, no XML with a DOCTYPE or entities), drops what does not name one of the service's domains, counts a report once, and keeps sums per domain and day in `Mail::REPORTS_DIR` for `Mail::REPORTS_KEEP_DAYS` days: DMARC `messages`/`passed`/`failed` and the sending addresses (those that fail most are kept), TLS `sessions`/`failed` and the kinds of failure. It never bounces a report it cannot read. Nobody checks who sent a report, so the numbers are for reading (`mail-reports json`, `Mail#delivery_report`) and for the metrics (`mail-reports summary` in the status); the only check is a warning when deliveries to us failed over TLS. The sums start anew with a deploy. `dmarc_policy` is what the DMARC record asks receivers to do; going to `reject` is a decision for somebody who has read the failing sources. The spec runs the script on report mails for real.

The live sync and certbot: `certbot --nginx` writes its certificate lines and port-80 redirects into `sites-available/cloudmodel.conf` of the running guest, so the file's hash never matches the manifest again. `NginxWorker#certbot_state` reads the remote file without those lines (`NginxWorker.without_certbot`) and calls it `:unchanged` when that equals the rendered config read the same way, `:changed` when it equals what the manifest recorded under `<path>#certbot` (written by `write_config_manifest` for services with `ssl_certbot`), and leaves everything else to the usual `:edited`/`:unrecorded`. The mail answers (`Mail::WEB_CONFIG`) are in the sync plan for the mail service of another guest (`Nginx#mail_answers_service`) and of the same guest (`Nginx#own_mail_answers_service`).

What mail programs are led to beyond the servers: with `client_token_login` (needs `client_setup` and `oauth2?`) the autoconfig answer names `OAuth2` before `password-cleartext` for both servers — Thunderbird skips a way it has no OAuth provider for, so the password stays the way of everybody else —, and with `groupware_url` (the root of a CardDAV/CalDAV server over TLS) every domain gets `_carddavs._tcp` and `_caldavs._tcp` SRV records with a `path=` TXT record beside them (`Mail#groupware_records`, RFC 6764), which is DNS alone: the domain itself needs no web server for it.

Two things a web server answers for the mail service (`Mail#web_answers?`): the Nginx service of the same guest, or that of another guest which names the mail guest (`Nginx#mail_answers_guest`; `Mail#web_guest` finds it, and another guest wins over the own web server — the service is invalid without either). That other guest is the way where the names need a certificate of their own while the mail guest's web server keeps the one it has. The deploy of the web server's guest writes `Mail::WEB_CONFIG` into `/etc/nginx/server.d` (the mail deploy on the same guest, the Nginx deploy and its live sync on another: a changed policy has to be served before its new id is in the DNS, so sync or redeploy the web guest first, then publish the records of the mail guest), which every server block of the site includes, so the answers are there under any name the web server is asked for — and that is the catch: the names `Mail#web_hostnames` have to lead to the guest (the service publishes CNAMEs to the external name of the web server's guest, except for names that guest carries itself as its name or a further name: those have their address records already, and a CNAME beside them is refused) **and** the web server's certificate has to name them, which is the business of whoever sets up the Nginx service (certbot with the names as alternative names of the guest, or a certificate that holds them). `tls_policy` (`testing`, `enforce`) serves the MTA-STS policy at `/.well-known/mta-sts.txt` (the MX is the name the service greets with; kept a day while `testing`, a week when `enforce`) and publishes `_mta-sts.<domain>` with an id that is a digest of the policy text, so every change makes senders fetch it again. Go to `enforce` only after `testing` showed no failures in the TLS reports: a sender that remembers an `enforce` policy holds its mail back when certificate or name stop fitting. `Mail#tls_policy_failures` fetches each policy with a checked certificate; the monitoring does so with the reputation lookup and warns (`tls_policy`). `client_setup` answers Thunderbird's `config-v1.1.xml` (both paths) and Outlook's `autodiscover.xml` (any case, any method, a fixed answer: IMAP 993 and submission 465, the mail address as the login name) and publishes the SRV records of RFC 6186. The answers are written as nginx `return` bodies in single quotes: nothing in them may hold one.

The network around a mail service, three fields that are on by default. `local_resolver`: the deploy installs unbound (`Mail::RESOLVER_CONFIG`, answers the guest only, validates with the trust anchor of the package) and writes `/etc/resolv.conf` itself — the resolver first, `CloudModel.config.dns_servers` behind it (`Mail#resolv_conf`, with `trust-ad`, without which glibc hides from Postfix that an answer was validated). The others are there because logins by token and the directory sync need names too when the resolver is down; the price is that DANE then believes a resolver across the network. rspamd is pointed at the resolver alone (`local.d/options.inc`): block lists refuse the public resolvers, and such a refusal looks like no listing. `screening`: port 25 belongs to postscreen (`master.cf`: `postscreen`, `smtpd pass`, `dnsblog`, `tlsproxy`), which refuses who talks before the greeting and who reaches `Mail::SCREENING_THRESHOLD` on `screening_lists` (Postfix's notation; always name the answers that mean a listing, lists answer `127.255.255.x` to an asker they refuse; a list that wants a key takes it as part of the zone). The tests after the greeting, which make every new sender come twice, stay off. `verify_tls` (never with a `relay_host`): `smtp_tls_security_level = dane` with `smtp_dns_support_level = dnssec` when there is a resolver (`Mail#dane?`), and `smtp_tls_policy_maps` asks `postfix-mta-sts-resolver` on `Mail::TLS_POLICY_PORT` with the configuration of its package. A domain with both gets the policy, not DANE (the policy map wins in Postfix), and while that daemon is down mail stays in the queue: both daemons are in `Mail#units`, so the monitoring says so. Tried on a Debian 13 without systemd: validation (`ad` for a signed zone, SERVFAIL for a broken one), a hasty client and a listed client refused at the door, a policy looked up, a DANE delivery verified with `posttls-finger`.

What mail may carry. `blocked_attachments` (with the filter): `Mail::FILTER_RULES` (`/etc/rspamd/rspamd.local.lua`) registers `BLOCKED_ATTACHMENT`, which looks at the name of every part and at the names inside archives rspamd can read (not inside an archive in an archive, not in an encrypted one) and refuses the mail with a text that names the extension; it holds for mail users send as for mail that comes in. The extensions go into Lua unescaped, so only what fits `Mail::EXTENSION_FORMAT` is written. With `virus_scan`, rspamd's `antivirus.conf` no longer has an `action` (that would force it for every finding): `patterns` give a finding its symbol by the name the scanner calls it, the first that fits — `CLAM_MACRO` (`Heuristics.OLE2.ContainsMacros`, switched on in `clamd.conf` as `OLE2BlockMacros`, the name the scripts of the distribution's package keep; `macro_alert`), `CLAM_UNOFFICIAL_MALWARE` and `CLAM_UNOFFICIAL` (names ending in `.UNOFFICIAL`, which the scanner gives every signature that is not an official one), else `CLAM_VIRUS`. `force_actions.conf` refuses `CLAM_VIRUS` and `CLAM_UNOFFICIAL_MALWARE`; `groups.conf` weighs the others (`Mail::EXTRA_SIGNATURE_SCORE`, `Mail::MACRO_SCORE`). The scanner names one finding per part, and an unofficial signature can be the one where an official one would have fit too — that is why malware by an unofficial name is refused as well (the test virus is found under such a name once the extra signatures are there). `extra_signatures` installs fangfrisch, writes `Mail::SIGNATURE_UPDATER_CONFIG` (Sanesecurity alone: the other providers want a key, and URLhaus ended its ClamAV download, 410 on 2026-12-22), makes its state as the scanner's user and enables the timer of the package. rspamd remembers a verdict per content for a while (Redis), so a mail tried twice gets the first answer. Tried on a Debian 13 with real mails: test virus with and without the extra signatures, a signature with a malware name and one without, `.exe` (also upper case, with a trailing dot), `.js` in a zip, a workbook with and without a macro project.

The certificate of Postfix and Dovecot is `ssl_cert`, a self-signed one without, or — `ssl_certbot` — the one Let's Encrypt gives the web server of the same guest (an Nginx service with `ssl_certbot`; the service is invalid without one, and unless the name it greets with is the guest's name or one of its further names, since certbot asks for exactly those). The daemons cannot wait for it: they start with the self-signed certificate, and `Mail::CERTIFICATE_SCRIPT` copies `/etc/letsencrypt/live/<name of the guest>/` to `Mail::TLS_DIR` when it is there, differs and names the mail server (`openssl x509 -checkhost`), then reloads both. It runs at boot after nginx (which asks for the certificate when it starts), after every nightly `certbot-renew.service` (a drop-in; that unit also asks again while there is none) and as certbot's deploy hook. Certbot's directory is on no volume: every deploy of the guest asks Let's Encrypt anew, which gives the same set of names five times a week. The monitoring warns while such a server still shows its own certificate (`certificate_waiting`). An MTA-STS policy in `enforce` and DANE on the other side both stand on this certificate. The spec runs the script for real.

Mail and backups. The mailboxes belong on a volume at `Mail::VMAIL_DIR` with `has_backups` on; the monitoring says so when they do not (`Mail#storage_status`, checks `mail_volume` and `mail_backups`). `LxdCustomVolume#restore` brings back the whole volume and rolls every mailbox back with it; one mailbox, or one mail, comes back another way, tried on a Dovecot 2.4.1 in a guest on ZFS: the backup snapshots the source keeps (`LxdCustomVolume::ZFS_SOURCE_BACKUP_KEEP`) are readable inside the guest under `/var/vmail/.zfs/snapshot/<snapshot>/` (the directory is hidden, `ls -a` does not show it), and Dovecot imports from there into a folder beside the live mail: `doveadm import -u <address> maildir:/var/vmail/.zfs/snapshot/<snapshot>/<domain>/<name>/Maildir Restored all` (or a search instead of `all`: `mailbox INBOX since 3d`). The mail lands under `Restored/…` with its folders, counts towards the quota, and its owner moves back what is wanted. Dovecot complains that it cannot lock `dovecot-uidlist` on the read-only snapshot and imports nevertheless (exit 0); copy the mailbox out of the snapshot first for a quiet run. A snapshot that is on the backup host only has to be sent to the host into a dataset of its own first (`zfs send <target>@<snapshot> | zfs receive <pool>/custom/<scratch>`), never into the live one. The filter's Redis and the web application's database are volumes of their own with their own backups; what the filter learned is not worth a restore.

With the filter on, a login may send to `send_limit` recipients within an hour (rspamd's `ratelimit`, the `user` bucket: every recipient counts, mail from outside does not; beyond the limit the client gets a 451). And the filter learns from the users (`junk_learning`): Dovecot runs a rule of the administrator when a mail program moves or copies a mail into Junk (`learn-junk.sieve`) or out of it (`learn-ham.sieve`, not when it goes to the trash), which hands the mail to `rspamc learn_spam`/`learn_ham` (`imap_sieve`, `sieve_imapsieve`, `sieve_extprograms`; the controller takes it from localhost without a password). The rules are compiled at deploy with `sievec -P sieve_imapsieve -P sieve_extprograms -x '+vnd.dovecot.pipe +vnd.dovecot.environment'`: plain `sievec` knows neither extension, and the user that runs the rules cannot write the compiled form next to them. What the junk rule files on delivery and what the scripts of the guest move (through `doveadm`) teaches nothing.

A mail service with `user_rules` lets everybody keep Sieve scripts for the own mailbox: Dovecot offers ManageSieve (`Mail::SIEVE_PORT`, STARTTLS, the logins of IMAP, in the ban rules with it), keeps the scripts next to the mail (`~/sieve`, active `~/.dovecot.sieve`) and runs the active one on delivery after the junk rule. The deploy installs `dovecot-managesieved` where the template has none yet.

With the filter on, one of those scripts has a meaning of its own: the one named `Mail::ALLOWED_SENDERS_SCRIPT` ("allowed-senders", put there like any other, active or not) runs before the junk rule (`sieve_script allowed`, `precedence` before that of the junk rule). A mail it files itself — say into the inbox, for a sender its user allows — is not judged by the junk rule and by no later script; a mail it leaves alone goes on as ever. This works per mailbox, so a mail to several people is junk for those who did not allow its sender. What such a script should ask is whether the mail is marked as junk, whether the sender is on the list and whether `Authentication-Results` (written by the filter, a sender's own header of that name is taken out) says the sender is who it claims; that is up to whoever writes the script. A mailbox without the script costs nothing: Dovecot skips what is not there (tried on 2.4.1; the compiled script is kept next to it). What the filter refuses outright never reaches a script.

The rules of a shared mailbox are changed by its members (`Mail#rule_logins?`: a directory, `user_rules` and tokens): a member logs in to ManageSieve as `<mailbox>*<login>` with its own token (`auth_master_user_separator`, a master `passdb members`). Who may is a file per mailbox under `Mail::RULE_LOGIN_DIR/sieve/`, written by the directory sync from the members and removed with the last of them. Three things keep that way in narrow, and a change must keep all three: the lines hold `{CRYPT}*`, so no password gets in; the path has `%{protocol}` in it and only the directory of the rules service exists, so such a login opens no mail and sends none; and the passdb ends a failed lookup (`result_failure = return-fail`), since Dovecot would otherwise log the asker in to its own mailbox under the name it asked for.

### Adding a New Service

1. Model: `app/models/cloud_model/services/my_service.rb` extending `Services::Base`
2. Register in `Services::Base.service_types`
3. Worker: `app/models/cloud_model/workers/services/my_service_worker.rb`
4. Templates: `app/views/cloud_model/guest/etc/my_service/`
5. Spec: `spec/models/cloud_model/services/my_service_spec.rb`
6. Worker spec: `spec/models/cloud_model/workers/services/my_service_worker_spec.rb`

### Configuration

```ruby
CloudModel.configure do |config|
  config.admin_email      = 'admin@example.com'
  config.ubuntu_version   = '22.04.4'
  config.php_version      = '8.4'
  config.ruby_version     = '3.4.13'   # the release to build on demand
  config.dns_servers      = %w[1.1.1.1 8.8.8.8]
  config.data_directory   = "#{Rails.root}/data"
end
```

## Rake Tasks

```bash
GUEST_ID=<id> bundle exec rake cloudmodel:guest:backup
bundle exec rake cloudmodel:guest:backup_all
HOST_ID=<id>  bundle exec rake cloudmodel:host:update_tinc_host_files
SOLR_IMAGE_ID=<id> bundle exec rake cloudmodel:solr_image:redeploy
```
