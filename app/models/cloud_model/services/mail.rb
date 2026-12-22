module CloudModel
  module Services
    # A mail server embedded in a {Guest}: Postfix takes and sends mail
    # (SMTP on 25, submission on 587 and 465), Dovecot keeps the mailboxes
    # and serves them (IMAP over TLS on 993). Postfix hands incoming mail to
    # Dovecot over LMTP and asks Dovecot who a client is, so there is one
    # place that knows the accounts.
    #
    # The accounts are the {#mailboxes} of the {#domains}; mail for any other
    # address of a domain is turned away while the sender still waits,
    # unless an entry of {#aliases} names where it goes. A client may send
    # only under an address that is its own mailbox or an alias leading to it.
    #
    # Login: with {#oauth2_introspection_url} set ({#oauth2?}), a client
    # logs in with an OAuth 2 access token (SASL OAUTHBEARER or XOAUTH2).
    # Dovecot shows the token to that URL as a Bearer token; an answer other
    # than 200 refuses the login, and {#oauth2_username_attribute} of the
    # answer must be the mailbox the client asked for. The lookup does not
    # tell which application a token was issued to: every token the provider
    # accepts for that user opens the mailbox. A mailbox with an entry in
    # {#password_hashes} can also log in with a password; one without has no
    # password that would fit.
    #
    # The mailboxes live as Maildir below {VMAIL_DIR}, meant to be a data
    # volume. TLS uses {#ssl_cert}; without one the deploy makes a
    # self-signed certificate, good for trying things out only.
    #
    # Filtering ({#spam_filter}, on by default): every message passes rspamd
    # before Postfix takes it. Incoming mail is checked (SPF, DKIM, DMARC,
    # content, block lists; unknown senders wait once with {#greylisting});
    # at {#spam_reject_score} it is refused, at {#spam_junk_score} marked and
    # filed into the Junk folder by Dovecot. Mail of logged-in clients is
    # signed with the DKIM key of its domain ({#dkim_keys}, made on the
    # first deploy and kept here, because a deploy builds a new container).
    # With {#virus_scan} attachments are shown to ClamAV as well, which needs
    # more than a gigabyte of memory; its signatures are kept fresh in
    # `/var/lib/clamav`, which starts with those of the template after every
    # deploy unless it is a data volume. What rspamd learns (its statistics,
    # the greylist) lives in a Redis of the guest and starts anew with every
    # deploy unless `/var/lib/redis` is a data volume.
    #
    # A login may send to {#send_limit} recipients within an hour; what goes
    # beyond is turned away for the moment ("try again later"), so that a
    # login in the wrong hands cannot send without end. With
    # {#junk_learning} the filter learns from the users: a mail somebody
    # moves into the Junk folder is shown to it as junk, one moved out of it
    # (other than into the trash) as wanted.
    #
    # Rules of the users ({#user_rules}, off by default): everybody may keep
    # Sieve scripts for the own mailbox (filing, an absence note), stored
    # next to the mail and run when mail is delivered, after the junk rule.
    # They are managed over ManageSieve ({SIEVE_PORT}, STARTTLS) with the
    # same logins as IMAP.
    #
    # {#dns_records} lists what the DNS of each domain has to say (MX, SPF,
    # DKIM, DMARC) before the world accepts its mail; setting the records
    # is not done here. Receivers are asked to treat mail that fails the
    # checks as {#dmarc_policy} says. With {#delivery_reports} the reports
    # other servers send about the mail of a domain (DMARC, TLS) arrive at
    # addresses of their own, `dmarc-reports@` and `tls-reports@`, and are
    # counted in the guest instead of read by somebody ({#delivery_report}).
    #
    # Three things about the network around the server, all on by default:
    # {#local_resolver} gives the guest a resolver of its own that checks
    # DNSSEC, {#screening} refuses clients on block lists and clients that
    # do not keep to the protocol at port 25 before a mail process is spent
    # on them, and {#verify_tls} checks the servers mail is delivered to
    # where their domain asks for it (DANE, MTA-STS).
    #
    # Two things a web server answers for the mail service (an {Nginx}
    # service beside this one, or that of another guest which names this
    # guest, see {#web_guest}), under names of the domains it has to have a
    # certificate for ({#web_hostnames}): with {#tls_policy} the
    # policy that tells other servers to deliver over TLS and to this server
    # only (MTA-STS), and with {#client_setup} the settings mail programs
    # ask for by the mail address (Thunderbird's autoconfig, Outlook's
    # autodiscover). The settings name the mail address as the login.
    #
    # Needs Dovecot 2.4 and its configuration syntax: the guest OS must be
    # one of {OS_VERSIONS}.
    class Mail < Base
      include CloudModel::Mixins::AcceptSizeStrings
      include CloudModel::Services::MailMonitoring

      # @!attribute [rw] hostname
      #   @return [String, nil] name the server greets with and its
      #     certificate is for; blank uses the guest's external hostname
      field :hostname, type: String, default: nil

      # @!attribute [rw] domains
      #   @return [Array<String>] domains the server takes mail for
      field :domains, type: Array, default: []

      # @!attribute [rw] mailboxes
      #   @return [Array<String>] addresses that have a mailbox
      field :mailboxes, type: Array, default: []

      # @!attribute [rw] aliases
      #   @return [String, nil] one alias a line: the address, then the
      #     addresses its mail goes to (`info@example.com ada@example.com, grace@example.com`)
      field :aliases, type: String, default: nil

      # @!attribute [rw] password_hashes
      #   @return [Hash{String => String}] mailbox => password hash in
      #     Dovecot's notation (`{PBKDF2}…`); see {#set_password}. The key is
      #     the address with its dots as `%2E` (see {.hash_key}).
      field :password_hashes, type: Hash, default: {}

      # @!attribute [rw] oauth2_introspection_url
      #   @return [String, nil] URL that answers whose token a Bearer token is
      field :oauth2_introspection_url, type: String, default: nil

      # @!attribute [rw] oauth2_username_attribute
      #   @return [String] attribute of the answer that holds the mailbox address
      field :oauth2_username_attribute, type: String, default: 'email'

      # @!attribute [rw] oauth2_ca
      #   @return [String, nil] CA certificates (PEM) the provider's
      #     certificate is checked against; blank uses the system's
      field :oauth2_ca, type: String, default: nil

      # @!attribute [rw] relay_host
      #   @return [String, nil] server all outgoing mail is handed to
      #     (`host` or `host:port`); blank delivers to the recipients' servers
      field :relay_host, type: String, default: nil

      # @!attribute [rw] message_size_limit
      #   @return [Integer] largest message taken, in bytes
      field :message_size_limit, type: Integer, default: 50 * 1024 * 1024

      # @!attribute [rw] spam_filter
      #   @return [Boolean] pass all mail through rspamd (checks, DKIM signing)
      field :spam_filter, type: Mongoid::Boolean, default: true

      # @!attribute [rw] greylisting
      #   @return [Boolean] let mail that looks doubtful from an unknown sender wait once
      field :greylisting, type: Mongoid::Boolean, default: true

      # @!attribute [rw] spam_junk_score
      #   @return [Float] score from which a message is marked and filed as junk
      field :spam_junk_score, type: Float, default: 6.0

      # @!attribute [rw] spam_reject_score
      #   @return [Float] score from which a message is refused
      field :spam_reject_score, type: Float, default: 15.0

      # @!attribute [rw] virus_scan
      #   @return [Boolean] show attachments to ClamAV; a message with a virus is refused
      field :virus_scan, type: Mongoid::Boolean, default: false

      # @!attribute [rw] send_limit
      #   @return [Integer, nil] how many recipients a login may send to
      #     within an hour, so that a login in the wrong hands cannot send
      #     without end; 0 or nil for no limit. Needs the filter.
      field :send_limit, type: Integer, default: 500

      # @!attribute [rw] junk_learning
      #   @return [Boolean] let the filter learn from what users do: a mail
      #     moved into the Junk folder is junk, one moved out of it (not
      #     into the trash) is not. Needs the filter.
      field :junk_learning, type: Mongoid::Boolean, default: true

      # @!attribute [rw] tls_policy
      #   @return [String, nil] whether the domains tell other servers to
      #     deliver over TLS to this server only (MTA-STS): `testing` (they
      #     report what would have failed), `enforce` (they do not deliver
      #     otherwise), blank for no policy. Needs a web server on the
      #     guest that answers for `mta-sts.<domain>` with a certificate.
      field :tls_policy, type: String, default: nil

      # @!attribute [rw] client_setup
      #   @return [Boolean] let mail programs find the settings of the
      #     server by the mail address: the answers Thunderbird and Outlook
      #     ask a web server of the domain for, and the SRV records. Needs a
      #     web server on the guest that answers for `autoconfig.<domain>`
      #     and `autodiscover.<domain>` with a certificate.
      field :client_setup, type: Mongoid::Boolean, default: false

      # @!attribute [rw] client_token_login
      #   @return [Boolean] with {#client_setup} and {#oauth2?}: the settings
      #     Thunderbird asks for name the login by token (`OAuth2`) before
      #     the password. A mail program that knows no OAuth provider for
      #     the server takes the next way, the password; one that does (by
      #     an add-on, by its own list) logs in without one.
      field :client_token_login, type: Mongoid::Boolean, default: false

      # @!attribute [rw] groupware_url
      #   @return [String, nil] where the users' address books and calendars
      #     are (the root of a CardDAV/CalDAV server, such as
      #     `https://cloud.example.com/remote.php/dav`). Published per domain
      #     as the SRV and TXT records of RFC 6764, by which a mail program
      #     finds both from the mail address. Blank: no such records.
      field :groupware_url, type: String, default: nil

      # @!attribute [rw] extra_signatures
      #   @return [Boolean] with {#virus_scan}: fetch signatures beyond the
      #     official ones (Sanesecurity; fangfrisch keeps them fresh). They name phishing and fresh malware early and are
      #     wrong more often: what only they find counts towards junk and
      #     is not refused. Off by default: it makes the guest fetch from
      #     third parties.
      field :extra_signatures, type: Mongoid::Boolean, default: false

      # @!attribute [rw] macro_alert
      #   @return [Boolean] with {#virus_scan}: an Office document that
      #     carries macros counts towards junk.
      field :macro_alert, type: Mongoid::Boolean, default: true

      # @!attribute [rw] blocked_attachments
      #   @return [Array<String>] file extensions no mail may carry, as an
      #     attachment or inside an archive: programs and scripts that run
      #     on a double click. Such a mail is refused and the sender told
      #     why. With the filter only; empty blocks nothing.
      field :blocked_attachments, type: Array, default: -> { BLOCKED_ATTACHMENTS.dup }

      # @!attribute [rw] local_resolver
      #   @return [Boolean] run a resolver of its own in the guest (unbound)
      #     that asks the name servers itself and checks DNSSEC. Block lists
      #     refuse the big public resolvers, and only a resolver on the
      #     machine can be believed about DNSSEC ({#verify_tls}).
      field :local_resolver, type: Mongoid::Boolean, default: true

      # @!attribute [rw] screening
      #   @return [Boolean] look at who connects to port 25 before a mail
      #     process is spent on it (postscreen): clients that talk before
      #     they are greeted and clients on {#screening_lists} are refused.
      field :screening, type: Mongoid::Boolean, default: true

      # @!attribute [rw] screening_lists
      #   @return [Array<String>] the block lists asked about a client, in
      #     Postfix's notation `<zone>[=<answer>][*<weight>]`; a client is
      #     refused from a weight of {SCREENING_THRESHOLD}. Name the answers
      #     that mean a listing: lists answer with other addresses when
      #     they refuse the asker.
      field :screening_lists, type: Array, default: -> { SCREENING_LISTS.dup }

      # @!attribute [rw] verify_tls
      #   @return [Boolean] check the server mail is delivered to where its
      #     domain asks for it: by DANE (with {#local_resolver}) and by the
      #     TLS policy of the domain (MTA-STS). Without, TLS is used where
      #     offered and nothing is checked. Not with a {#relay_host}.
      field :verify_tls, type: Mongoid::Boolean, default: true

      # @!attribute [rw] dmarc_policy
      #   @return [String] what receivers are asked to do with mail under a
      #     domain that fails its checks: `none` (only report), `quarantine`
      #     (treat as junk) or `reject`
      field :dmarc_policy, type: String, default: 'quarantine'

      # @!attribute [rw] delivery_reports
      #   @return [Boolean] take the reports other servers send about the
      #     mail of the domains (DMARC, TLS) at addresses of their own and
      #     count them in the guest; off, DMARC reports are asked to go to
      #     the postmaster
      field :delivery_reports, type: Mongoid::Boolean, default: true

      # @!attribute [rw] user_rules
      #   @return [Boolean] let users keep Sieve scripts of their own and
      #     manage them over ManageSieve
      field :user_rules, type: Mongoid::Boolean, default: false

      # @!attribute [rw] full_text_search
      #   @return [Boolean] keep an index of the words of every mail, so that
      #     a search in the text of mail does not read every mail
      field :full_text_search, type: Mongoid::Boolean, default: false

      # @!attribute [rw] deferred_mail
      #   @return [Boolean] let mail be put aside until a time: it waits in
      #     a folder of its mailbox and comes back into the inbox when due
      field :deferred_mail, type: Mongoid::Boolean, default: false

      # @!attribute [rw] folder_retention
      #   @return [Boolean] let the owner of a mailbox say how long a folder
      #     keeps its mail: older mail is cleared out once a day
      field :folder_retention, type: Mongoid::Boolean, default: false

      # @!attribute [rw] mailbox_quota
      #   @return [Integer, nil] how much mail a mailbox may hold, in bytes;
      #     nil counts nothing. Takes a string with a unit ("10G"). A
      #     mailbox of the directory may name a size of its own.
      field :mailbox_quota, type: Integer, default: nil

      # @!attribute [rw] login_ban
      #   @return [Boolean] shut addresses that keep failing to log in out
      #     of the mail ports (fail2ban)
      field :login_ban, type: Mongoid::Boolean, default: true

      # @!attribute [rw] login_ban_ignored
      #   @return [Array<String>] addresses and networks that are never
      #     shut out, e.g. a webmailer that logs in for many users
      field :login_ban_ignored, type: Array, default: []

      # @!attribute [rw] dkim_selector
      #   @return [String] selector the DKIM keys are published under
      field :dkim_selector, type: String, default: 'mail'

      # @!attribute [rw] dkim_keys
      #   @return [Hash{String => String}] domain => private key (PEM) its
      #     mail is signed with; see {#generate_dkim_keys}. Keys as in {.hash_key}.
      field :dkim_keys, type: Hash, default: {}

      # @!attribute [rw] directory_url
      #   @return [String, nil] where the guest fetches further mailboxes,
      #     addresses and aliases from, next to the fixed lists above: an
      #     HTTPS address that answers a GET with the export described in
      #     {#directory?}. Blank: the fixed lists are all there is.
      field :directory_url, type: String, default: nil

      # @!attribute [rw] directory_token
      #   @return [String, nil] the bearer token the guest shows the
      #     directory; made when a {#directory_url} is set. The directory
      #     is given {#directory_token_digest}, not the token.
      field :directory_token, type: String, default: nil

      # @!attribute [rw] notice_url
      #   @return [String, nil] where the guest says that mail came for a
      #     mailbox, so that somebody (a webmailer) can tell its user who
      #     has no mail program open: an HTTPS address that takes the POST
      #     described in {#notice?}. Blank: nobody is told.
      field :notice_url, type: String, default: nil

      # @!attribute [rw] notice_token
      #   @return [String, nil] the bearer token the guest shows there;
      #     made when a {#notice_url} is set. The other side is given
      #     {#notice_token_digest}, not the token.
      field :notice_token, type: String, default: nil

      # @!attribute [rw] ssl_cert
      #   @return [CloudModel::Certificate, nil] certificate of {#effective_hostname}
      belongs_to :ssl_cert, class_name: 'CloudModel::Certificate', optional: true

      # @!attribute [rw] ssl_certbot
      #   @return [Boolean] whether Postfix and Dovecot use the certificate
      #     Let's Encrypt gives the web server of the guest (an {Nginx}
      #     service with `ssl_certbot` beside this one) instead of
      #     {#ssl_cert}. The name the service greets with has to be a name
      #     of the guest, so that the certificate holds it. The daemons
      #     start with a self-signed certificate and get the real one from
      #     {CERTIFICATE_SCRIPT}: at boot once the web server is up, and
      #     after every run of the renewal.
      field :ssl_certbot, type: Mongoid::Boolean, default: false

      # Guest OS versions that ship Dovecot 2.4.
      OS_VERSIONS = %w[debian-13].freeze

      # The mailboxes; meant to be a data volume.
      VMAIL_DIR = '/var/vmail'.freeze
      # The system user that owns every mailbox.
      VMAIL_USER = 'vmail'.freeze
      VMAIL_UID = 5000
      # Certificate and key Postfix and Dovecot both read.
      TLS_DIR = '/etc/mail/tls'.freeze
      CERT_PATH = "#{TLS_DIR}/mail.crt".freeze
      KEY_PATH = "#{TLS_DIR}/mail.key".freeze
      OAUTH2_CA_PATH = "#{TLS_DIR}/oauth2-ca.crt".freeze
      # Copies the certificate of the guest's web server to where the mail
      # daemons read theirs, when it changed and names the mail server.
      CERTIFICATE_SCRIPT = '/usr/local/sbin/mail-certificate'.freeze
      # A password field no password fits (an empty one would fit the empty password).
      NO_PASSWORD = '{CRYPT}*'.freeze

      PBKDF2_ROUNDS = 100_000

      # Where rspamd reads the DKIM keys from.
      DKIM_DIR = '/var/lib/rspamd/dkim'.freeze
      # Failed logins of one address within ten minutes before it is shut out.
      LOGIN_BAN_RETRIES = 5
      # What the filter learned (statistics, greylist, reputation), kept by
      # its Redis; meant to be a data volume like {VMAIL_DIR}.
      FILTER_DATA_DIR = '/var/lib/redis'.freeze
      # The signatures of the virus scan, kept fresh by their updater; meant
      # to be a data volume as well, or every deploy starts again with the
      # signatures of the template. {SIGNATURE_SEED_DIR} holds those for a
      # volume that comes empty.
      SIGNATURE_DIR = '/var/lib/clamav'.freeze
      SIGNATURE_SEED_DIR = '/var/lib/clamav.seed'.freeze
      # Port rspamd takes mail from Postfix on (milter), on localhost.
      MILTER_PORT = 11332
      DKIM_KEY_BITS = 2048
      DMARC_POLICIES = %w[none quarantine reject].freeze
      # What runs on a double click, on Windows mostly: no mail carries it.
      BLOCKED_ATTACHMENTS = %w[ade adp apk appx bat cab chm cmd com cpl diagcab dll dmg exe hta img ins iso isp jar jnlp js jse lib lnk mde msc msi msix msp mst nsh pif ps1 scr sct shb sys vb vbe vbs vhd vhdx vxd wsc wsf wsh xll].freeze
      EXTENSION_FORMAT = /\A[a-z0-9_-]{1,16}\z/
      # scores of what the scanner finds beside viruses
      EXTRA_SIGNATURE_SCORE = 6.0
      MACRO_SCORE = 4.0
      SIGNATURE_UPDATER_CONFIG = '/etc/fangfrisch.conf'.freeze
      SIGNATURE_UPDATER_DIR = '/var/lib/fangfrisch'.freeze
      FILTER_RULES = '/etc/rspamd/rspamd.local.lua'.freeze

      # Block lists asked about clients on port 25: one listing on the
      # first is enough, the others need each other.
      SCREENING_LISTS = ['zen.spamhaus.org=127.0.0.[2..11]*2', 'bl.spamcop.net=127.0.0.2', 'psbl.surriel.com=127.0.0.2'].freeze
      SCREENING_THRESHOLD = 2
      SCREENING_LIST_FORMAT = /\A[a-z0-9]([a-z0-9.-]*[a-z0-9])?(=127(\.(\d{1,3}|\[[\d.;]+\])){3})?(\*-?\d{1,2})?\z/i
      RESOLVER_CONFIG = '/etc/unbound/unbound.conf.d/mail.conf'.freeze
      # where the daemon answers that looks up the TLS policies of other domains
      TLS_POLICY_PORT = 8461
      TLS_POLICIES = %w[testing enforce].freeze
      # How long another server may keep the policy, in seconds: a day
      # while it is tried out, a week once it holds.
      TLS_POLICY_MAX_AGE = { 'testing' => 86_400, 'enforce' => 604_800 }.freeze
      # What the web server of the guest answers for the mail service: a
      # file the web server's configuration includes.
      WEB_CONFIG = '/etc/nginx/server.d/mail.conf'.freeze
      # Reports of other servers about the mail of the domains: the script
      # that counts them, its settings, where it keeps its sums (they start
      # anew with a deploy), for how many days, the local name Postfix
      # pipes them to, and the addresses of a domain they are sent to.
      REPORTS_SCRIPT = '/usr/local/sbin/mail-reports'.freeze
      REPORTS_CONFIG = '/etc/mail/reports.json'.freeze
      REPORTS_DIR = '/var/spool/mail-reports'.freeze
      REPORTS_KEEP_DAYS = 35
      REPORTS_ALIAS = 'mail-reports'.freeze
      REPORT_ADDRESSES = { dmarc: 'dmarc-reports', tls: 'tls-reports' }.freeze

      # Learning from what users move: the rules Dovecot runs when a mail
      # is moved into or out of the Junk folder, and the programs they
      # hand the mail to.
      SIEVE_DIR = '/etc/dovecot/sieve'.freeze
      SIEVE_BIN_DIR = "#{SIEVE_DIR}/bin".freeze
      LEARN_SCRIPTS = { 'learn-junk' => 'learn_spam', 'learn-ham' => 'learn_ham' }.freeze

      # The directory export in the guest: script, its settings, the token,
      # the fixed lists as rendered at deploy, and the last good export
      # (on the mailbox volume, so it outlives a redeploy).
      DIRECTORY_SCRIPT = '/usr/local/sbin/mail-directory-sync'.freeze
      DIRECTORY_DIR = '/etc/mail/directory'.freeze
      DIRECTORY_CONFIG = "#{DIRECTORY_DIR}/config.json".freeze
      DIRECTORY_TOKEN_FILE = "#{DIRECTORY_DIR}/token".freeze
      DIRECTORY_BASE_DIR = "#{DIRECTORY_DIR}/base".freeze
      DIRECTORY_STATE_DIR = "#{VMAIL_DIR}/.mail-directory".freeze
      # Minutes between two fetches.
      DIRECTORY_INTERVAL = 5
      # App passwords a login of the directory can have besides its token:
      # Dovecot has one password per name and file, so there is a file per
      # password, asked one after the other.
      APP_PASSWORD_SLOTS = 5
      APP_PASSWORD_FILE = '/etc/dovecot/app-passwords.%d'.freeze
      # Who sees which mailbox of another: the directory can share a mailbox
      # with further logins (members). Written by the sync, read by Dovecot.
      SHARED_MAP_FILE = '/etc/dovecot/shared-mailboxes'.freeze
      # What Dovecot lists the mailboxes shared with a login under.
      SHARED_PREFIX = 'shared/'.freeze
      # The rules of a shared mailbox: a member changes them by logging in
      # to the rules service as the mailbox, with its own token, written
      # as <mailbox><separator><login>. Who may do so for which mailbox is
      # a file per mailbox, written by the sync; there is a directory per
      # service that takes such a login, and only the one of the rules.
      RULE_LOGIN_DIR = '/etc/dovecot/rule-logins'.freeze
      RULE_LOGIN_SERVICE = 'sieve'.freeze
      RULE_LOGIN_SEPARATOR = '*'.freeze

      # Mail that is put aside until a time: the folder it waits in, the
      # entry of the folder's metadata that names the time of a mail (the
      # UID of the mail is appended; the value is a UTC time,
      # "2026-12-24T08:00:00Z"), and how long a mail without a time may
      # stay there, in seconds.
      DUE_SCRIPT = '/usr/local/sbin/mail-due'.freeze
      DUE_CONFIG = '/etc/mail/due.json'.freeze
      DUE_FOLDER = 'Snoozed'.freeze
      DUE_ENTRY = '/private/vendor/cloudmodel/due'.freeze
      DUE_GRACE = 300
      # Mail that is sent at a time: the folder the finished mail waits in,
      # the header that names its time (a UTC time as above; taken out
      # before the mail goes), where the script keeps what it has handed
      # over (on the mailbox volume: it has to outlive the guest), and
      # after how many seconds past its time a mail is no longer sent.
      SEND_FOLDER = 'Scheduled'.freeze
      SEND_HEADER = 'X-Cloudmodel-Send-At'.freeze
      # The header of such a mail that asks for notices of its delivery
      # ("success, failure, delay"; taken out before the mail goes).
      SEND_NOTIFY_HEADER = 'X-Cloudmodel-Notify'.freeze
      SEND_JOURNAL = "#{VMAIL_DIR}/.mail-due".freeze
      SEND_OVERDUE = 86_400

      # How long a folder keeps its mail: the entry of the metadata of the
      # inbox that names the days of a folder (the UTF-8 bytes of the
      # folder's name as hex digits are appended), the most days it may
      # name, the folders whose old mail is deleted instead of put into
      # the trash, and the folders that are never cleared (what is still on
      # its way, and the mailboxes of others a member opens: their mail is
      # not the member's to clear, and would land in the member's trash).
      RETENTION_SCRIPT = '/usr/local/sbin/mail-retention'.freeze
      RETENTION_CONFIG = '/etc/mail/retention.json'.freeze
      RETENTION_ENTRY = '/private/vendor/cloudmodel/retention'.freeze
      RETENTION_MAX_DAYS = 3650
      RETENTION_FINAL_FOLDERS = %w[Trash Junk].freeze
      RETENTION_KEPT_FOLDERS = (%w[Drafts] + [DUE_FOLDER, SEND_FOLDER, SHARED_PREFIX.chomp('/')]).freeze

      # Senders a user allows: the name of the script among a user's own
      # (kept over ManageSieve, {#user_rules}) that Dovecot runs before the
      # junk rule. What it files itself is not judged by that rule.
      ALLOWED_SENDERS_SCRIPT = 'allowed-senders'.freeze

      # Telling that mail came: the script Dovecot runs after a delivery,
      # the token it shows, how long it waits for an answer (a delivery
      # waits with it), and the folders nobody is told about.
      NOTICE_SCRIPT = '/etc/dovecot/mail-notice.lua'.freeze
      NOTICE_TOKEN_FILE = '/etc/dovecot/mail-notice.token'.freeze
      NOTICE_TIMEOUT = 2
      NOTICE_QUIET_FOLDERS = (%w[Junk Trash Drafts Sent] + [DUE_FOLDER, SEND_FOLDER]).freeze

      SMTP_PORT = 25
      SUBMISSION_PORT = 587
      SUBMISSIONS_PORT = 465
      IMAPS_PORT = 993
      SIEVE_PORT = 4190

      # A domain or an address as they may appear in a configuration file:
      # no blanks, no characters with a meaning in a Postfix table, a
      # Dovecot passwd-file or a path.
      DOMAIN_FORMAT = /\A[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+\z/
      LOCAL_PART_FORMAT = /\A[a-z0-9](?:[a-z0-9._+-]*[a-z0-9_+-])?\z/
      RELAY_HOST_FORMAT = /\A\[?[a-zA-Z0-9.-]+\]?(?::\d{1,5})?\z/

      before_validation :normalize_lists
      before_validation :ensure_directory_token
      before_validation :ensure_notice_token

      validates :hostname, format: { with: DOMAIN_FORMAT }, allow_blank: true
      validates :oauth2_introspection_url, format: { with: %r{\Ahttps?://[^\s"\\{}#]+\z} }, allow_blank: true
      validates :oauth2_username_attribute, format: { with: /\A[A-Za-z0-9_.-]+\z/ }
      validate :oauth2_ca_must_be_certificates
      validates :groupware_url, format: { with: %r{\Ahttps://[A-Za-z0-9.-]+(:\d+)?(/[A-Za-z0-9._~/-]*)?\z} }, allow_blank: true
      validate :client_token_login_needs_setup_and_tokens
      validates :directory_url, format: { with: %r{\Ahttps://[^\s"\\{}#]+\z} }, allow_blank: true
      validates :notice_url, format: { with: %r{\Ahttps://[^\s"\\{}#]+\z} }, allow_blank: true
      validates :relay_host, format: { with: RELAY_HOST_FORMAT }, allow_blank: true
      validates :message_size_limit, numericality: { only_integer: true, greater_than: 0 }
      validates :send_limit, numericality: { only_integer: true, greater_than_or_equal_to: 0 }, allow_nil: true
      validates :dmarc_policy, inclusion: { in: DMARC_POLICIES }
      validates :tls_policy, inclusion: { in: TLS_POLICIES }, allow_blank: true
      validate :web_answers_need_a_web_server
      before_validation :clear_ssl_cert_for_certbot
      validate :certbot_needs_the_web_server_and_the_name
      validate :screening_lists_must_be_lists
      validate :blocked_attachments_must_be_extensions
      validate :report_addresses_must_be_free
      validates :dkim_selector, format: { with: /\A[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\z/ }
      validates :spam_junk_score, numericality: { greater_than: 0 }
      validates :spam_reject_score, numericality: { greater_than: 0 }
      validate :reject_score_must_be_above_junk_score
      validate :virus_scan_needs_the_filter
      validate :login_ban_ignored_must_be_addresses
      validate :domains_must_be_domains
      validate :mailboxes_must_be_addresses_of_the_domains
      validate :aliases_must_lead_somewhere
      validate :password_hashes_must_belong_to_mailboxes
      validate :guest_os_must_ship_dovecot_2_4
      validate :guest_must_have_a_hostname
      validate :mailbox_quota_must_be_a_size

      def kind
        :mail
      end

      def components_needed
        needed = [:postfix, :dovecot]
        needed << :rspamd if spam_filter
        needed << :clamav if spam_filter && virus_scan
        needed << :fail2ban if login_ban
        (needed + super).uniq
      end

      # The world delivers to port 25 and clients come from anywhere; every
      # port but 25 wants a login over TLS.
      def allow_public_service?
        true
      end

      def used_ports
        ports = [[SMTP_PORT, :tcp], [SUBMISSIONS_PORT, :tcp], [SUBMISSION_PORT, :tcp], [IMAPS_PORT, :tcp]]
        ports << [SIEVE_PORT, :tcp] if user_rules
        ports
      end

      # @return [String, nil] the name the server goes by
      def effective_hostname
        hostname.presence || guest&.external_hostname.presence
      end

      # @return [Boolean] whether clients can log in with an OAuth 2 token
      def oauth2?
        oauth2_introspection_url.present?
      end

      # @return [Boolean] whether logins are limited in how much they send
      def send_limit?
        spam_filter && send_limit.to_i > 0
      end

      # @return [Boolean] whether the filter learns from what users move
      def junk_learning?
        spam_filter && junk_learning
      end

      # @return [Boolean] whether signatures beyond the official ones are fetched
      def extra_signatures?
        spam_filter && virus_scan && extra_signatures
      end

      # @return [Boolean] whether documents with macros count towards junk
      def macro_alert?
        spam_filter && virus_scan && macro_alert
      end

      # @return [Array<String>] the extensions no mail may carry, as the
      #   filter compares them
      def blocked_extensions
        Array(blocked_attachments).map { |ext| ext.to_s.downcase.delete_prefix('.') }.reject(&:blank?).uniq
      end

      # @return [Array<String>] those of {#blocked_extensions} that are
      #   extensions: only these are written into the rules of the filter
      def blocked_extensions_for_rules
        blocked_extensions.grep(EXTENSION_FORMAT)
      end

      # @return [Boolean] whether the TLS of servers mail goes to is checked
      def verify_tls?
        verify_tls && relay_host.blank?
      end

      # @return [Boolean] whether deliveries follow DANE: only a resolver on
      #   the machine can be believed about DNSSEC
      def dane?
        verify_tls? && local_resolver
      end

      # @return [String] the resolver configuration of the guest: its own
      #   resolver first, the configured ones behind it for when it is down
      def resolv_conf
        lines = ["# Written by the deploy of the mail service: the resolver of the guest", "# first, the others for when it does not answer.", "nameserver 127.0.0.1"]
        lines += Array(CloudModel.config.dns_servers).map { |server| "nameserver #{server}" }
        lines << "options edns0 trust-ad timeout:2"
        lines.join("\n") + "\n"
      end

      # @return [Boolean] whether the domains publish a policy for TLS (MTA-STS)
      def tls_policy?
        tls_policy.present?
      end

      # @return [String] the policy as other servers fetch it from
      #   `https://mta-sts.<domain>/.well-known/mta-sts.txt`
      def tls_policy_text
        ["version: STSv1", "mode: #{tls_policy}", "mx: #{effective_hostname}", "max_age: #{TLS_POLICY_MAX_AGE.fetch(tls_policy.to_s, 86_400)}"].join("\r\n") + "\r\n"
      end

      # @return [String] names the policy: other servers fetch it again when this changes
      def tls_policy_id
        Digest::SHA256.hexdigest(tls_policy_text)[0, 20]
      end

      # @return [Boolean] whether the web server of the guest answers for the mail service
      def web_answers?
        tls_policy? || client_setup
      end

      # The guest whose web server answers for the mail service: another
      # guest with an {Nginx} service that names this one
      # ({Nginx#mail_answers_guest}), else this guest where it has a web
      # server itself. Another guest wins: that is what it was set up for.
      # @return [CloudModel::Guest, nil]
      def web_guest
        return unless guest

        other = guest.id && CloudModel::Guest.where(:id.ne => guest.id, 'services.mail_answers_guest_id' => guest.id).first
        other || (guest if own_web_server?)
      end

      # @return [Boolean] whether the web server of this very guest answers
      def web_answers_here?
        web_answers? && own_web_server? && web_guest == guest
      end

      # @return [Boolean] whether this guest has a web server itself
      def own_web_server?
        !!guest&.services&.any? { |service| service.is_a?(CloudModel::Services::Nginx) }
      end

      # @return [Array<String>] the names the web server has to answer
      #   for, with a certificate that names them
      def web_hostnames
        names = []
        names += domains.map { |domain| "mta-sts.#{domain}" } if tls_policy?
        names += domains.flat_map { |domain| ["autoconfig.#{domain}", "autodiscover.#{domain}"] } if client_setup
        names
      end

      # @param kind [Symbol] `:dmarc` or `:tls`
      # @return [String] the address of a domain such reports are sent to
      def report_address kind, domain
        "#{REPORT_ADDRESSES.fetch(kind)}@#{domain}"
      end

      # @return [Array<String>] the addresses the service keeps for itself
      def report_addresses
        return [] unless delivery_reports

        domains.flat_map { |domain| REPORT_ADDRESSES.keys.map { |kind| report_address(kind, domain) } }
      end

      # @return [Hash] the settings of the script that counts the reports
      def reports_config
        { domains: domains, dir: REPORTS_DIR, keep_days: REPORTS_KEEP_DAYS }
      end

      # What other servers reported about the mail of the domains, as the
      # guest counted it: `{'dmarc' => {domain => {day => sums}}, 'tls' => …}`.
      # A DMARC day has `reports`, `messages`, `passed`, `failed` and
      # `sources` (sending address => `passed`/`failed`), a TLS day
      # `reports`, `sessions`, `failed` and `failures` (kind => number).
      # Nobody checks who sent a report: the numbers are for reading.
      # @return [Hash, nil] nil when the guest cannot be asked
      def delivery_report
        return nil unless delivery_reports

        success, out = guest.exec "#{REPORTS_SCRIPT} json"
        success ? JSON.parse(out.to_s) : nil
      rescue StandardError
        nil
      end

      # Whether the guest takes mailboxes, addresses and aliases from a
      # directory next to the fixed lists. The directory answers
      #
      #     {"version": 1,
      #      "mailboxes": [{"address": "ada@example.com", "owners": ["ada@login.example"], "addresses": ["a.l@example.com"]}],
      #      "aliases": [{"address": "info@example.com", "targets": ["ada@example.com"]}]}
      #
      # A mailbox is opened by its owners: the names their logins go by
      # (the claim of their token), which need not be addresses of this
      # server. The guest fetches it every {DIRECTORY_INTERVAL} minutes and
      # at start, keeps working on the last good copy while the directory
      # is down, takes only addresses of its own domains, and never lets
      # the directory change a mailbox or alias of the fixed lists.
      # @return [Boolean]
      def directory?
        directory_url.present?
      end

      # Whether a member of a shared mailbox can change its rules: where
      # there are shared mailboxes (the directory), rules of users, and
      # tokens to tell who asks. A password never opens this way in.
      # @return [Boolean]
      def rule_logins?
        directory? && user_rules && oauth2?
      end

      # @return [String, nil] SHA-256 of the token, in hex: what the
      #   directory is told to accept
      def directory_token_digest
        Digest::SHA256.hexdigest(directory_token) if directory_token.present?
      end

      # Whether somebody is told when mail came. After Dovecot has put a
      # mail into a mailbox (not into junk, the trash and the like) it
      # sends `POST <notice_url>` with `Authorization: Bearer <token>` and
      # the JSON body `{"mailbox": "<address>", "folder": "<folder>"}`:
      # whose mailbox, and where the mail went. Nothing of the mail itself
      # leaves the guest. The answer does not matter to the delivery; one
      # that does not come holds a delivery up for {NOTICE_TIMEOUT} seconds.
      # @return [Boolean]
      def notice?
        notice_url.present?
      end

      # @return [String, nil] SHA-256 of the token, in hex: what the other
      #   side is told to accept
      def notice_token_digest
        Digest::SHA256.hexdigest(notice_token) if notice_token.present?
      end

      # @param size [String, Numeric, nil] bytes, or a number with a unit; blank for none
      def mailbox_quota= size
        @mailbox_quota_unreadable = false
        self[:mailbox_quota] = size.blank? ? nil : accept_size_string_parser(size)
      rescue RuntimeError
        @mailbox_quota_unreadable = true
        self[:mailbox_quota] = nil
      end

      # @return [Boolean] whether the size of mailboxes is counted and limited
      def quota?
        mailbox_quota.to_i > 0
      end

      # @return [Integer] what the trash may hold beyond the size of the
      #   mailbox: who is full must still be able to throw mail away
      def trash_quota_extra
        mailbox_quota.to_i / 10
      end

      # @return [Hash] the settings of the script in the guest
      # @return [Array<String>] the password files of the app passwords
      def self.app_password_files
        (1..APP_PASSWORD_SLOTS).map { |slot| APP_PASSWORD_FILE % slot }
      end

      # @return [Hash] the settings of the script that brings back mail that is due
      def due_config
        {
          doveadm: ['/usr/bin/doveadm'], folder: DUE_FOLDER, entry: DUE_ENTRY, grace: DUE_GRACE,
          send: {
            folder: SEND_FOLDER, header: SEND_HEADER, notify_header: SEND_NOTIFY_HEADER, sent: 'Sent', drafts: 'Drafts', sendmail: ['/usr/sbin/sendmail'],
            sender_lookup: ['/usr/sbin/postmap', '-q'], sender_map: 'hash:/etc/postfix/sender_login',
            journal: SEND_JOURNAL, overdue: SEND_OVERDUE, notice_from: postmaster_address
          }
        }
      end

      # @return [Hash] the settings of the script that clears folders of old mail
      def retention_config
        {
          doveadm: ['/usr/bin/doveadm'], entry: RETENTION_ENTRY, trash: 'Trash', final: RETENTION_FINAL_FOLDERS,
          kept: RETENTION_KEPT_FOLDERS, separator: '/', max_days: RETENTION_MAX_DAYS
        }
      end

      # @return [Boolean] whether small values are kept with the folders of a
      #   mailbox (METADATA): the times of mail put aside, the days of a folder
      def metadata?
        deferred_mail || folder_retention
      end

      def directory_config
        {
          url: directory_url, token_file: DIRECTORY_TOKEN_FILE, domains: domains, uid: VMAIL_UID, vmail_dir: VMAIL_DIR,
          base_dir: DIRECTORY_BASE_DIR, state_dir: DIRECTORY_STATE_DIR, users_file: '/etc/dovecot/users', users_group: 'dovecot',
          postfix_dir: '/etc/postfix', postmap: '/usr/sbin/postmap', timeout: 15, guard_from: 4,
          app_password_files: self.class.app_password_files,
          shared_map_file: SHARED_MAP_FILE, shared_map_group: VMAIL_USER,
          rule_login_dir: (rule_logins? ? "#{RULE_LOGIN_DIR}/#{RULE_LOGIN_SERVICE}" : nil), rule_login_group: 'dovecot',
          quota: quota?
        }
      end

      # @return [String] the address postmaster notices are sent from
      def postmaster_address
        "postmaster@#{domains.first || effective_hostname}"
      end

      # @param value [String] domains separated by lines, commas or spaces
      def domains_string= value
        self.domains = value.to_s.split(/[\s,]+/)
      end

      # @return [String] the domains, one per line
      def domains_string
        Array(domains).join("\n")
      end

      # @param value [String] addresses and networks separated by lines, commas or spaces
      def login_ban_ignored_string= value
        self.login_ban_ignored = value.to_s.split(/[\s,]+/)
      end

      # @return [String] the addresses never shut out, one per line
      def login_ban_ignored_string
        Array(login_ban_ignored).join("\n")
      end

      # @param value [String] block lists separated by lines, commas or spaces
      def screening_lists_string= value
        self.screening_lists = value.to_s.split(/[\s,]+/).reject(&:blank?)
      end

      # @return [String] the block lists asked about clients, one per line
      def screening_lists_string
        Array(screening_lists).join("\n")
      end

      # @param value [String] file extensions separated by lines, commas or spaces
      def blocked_attachments_string= value
        self.blocked_attachments = value.to_s.split(/[\s,]+/).reject(&:blank?)
      end

      # @return [String] the extensions no mail may carry, on one line
      def blocked_attachments_string
        blocked_extensions.join(' ')
      end

      # @param value [String] addresses separated by lines, commas or spaces
      def mailboxes_string= value
        self.mailboxes = value.to_s.split(/[\s,]+/)
      end

      # @return [String] the mailboxes, one per line
      def mailboxes_string
        Array(mailboxes).join("\n")
      end

      # MongoDB takes no dot in a key of a hash: the keys of
      # {#password_hashes} are written with `%2E` in its place.
      # @return [String]
      def self.hash_key address
        address.to_s.strip.downcase.gsub('.', '%2E')
      end

      # Sets or, with a blank password, removes the password of a mailbox.
      # The password itself is not kept: what is stored is a salted
      # PBKDF2 hash in Dovecot's notation.
      # @param address [String] one of {#mailboxes}
      # @param password [String, nil]
      def set_password address, password
        key = self.class.hash_key(address)
        hashes = password_hashes.to_h.dup
        if password.blank?
          hashes.delete key
        else
          salt = SecureRandom.hex(16)
          digest = OpenSSL::PKCS5.pbkdf2_hmac_sha1(password.to_s, salt, PBKDF2_ROUNDS, 20).unpack1('H*')
          hashes[key] = "{PBKDF2}$1$#{salt}$#{PBKDF2_ROUNDS}$#{digest}"
        end
        self.password_hashes = hashes
      end

      # Makes the DKIM key of every domain that has none; existing keys are
      # kept, so that the published records stay right.
      # @return [Boolean] whether a key was made
      def generate_dkim_keys
        keys = dkim_keys.to_h.dup
        missing = domains.reject { |domain| keys[self.class.hash_key(domain)].present? }
        missing.each { |domain| keys[self.class.hash_key(domain)] = OpenSSL::PKey::RSA.generate(DKIM_KEY_BITS).to_pem }
        self.dkim_keys = keys
        missing.any?
      end

      # @return [String, nil] the private DKIM key of a domain (PEM)
      def dkim_key domain
        dkim_keys.to_h[self.class.hash_key(domain)].presence
      end

      # @return [String, nil] what the DKIM record of a domain has to say
      def dkim_record_value domain
        key = dkim_key(domain) or return nil
        public_key = Base64.strict_encode64(OpenSSL::PKey::RSA.new(key).public_key.to_der)
        "v=DKIM1; k=rsa; p=#{public_key}"
      end

      # What the DNS of the domains has to say before the world accepts
      # their mail. SPF names this server as the only sender; DMARC asks
      # receivers to treat what fails as {#dmarc_policy} says and to report
      # (to the address the guest counts reports at, see {#delivery_reports},
      # where TLS reports go as well; else to the postmaster).
      # @return [Array<Hash>] `:name`, `:type`, `:value`
      def dns_records
        return [] if domains.blank?

        # Receivers also check the name the server greets with (HELO): it
        # sends as itself only, from its own address.
        helo = effective_hostname.to_s.downcase
        host_records = helo.blank? || domains.include?(helo) ? [] : [{ name: helo, type: 'TXT', value: 'v=spf1 a -all' }]
        host_records + domains.flat_map do |domain|
          records = [
            { name: domain, type: 'MX', value: "10 #{effective_hostname}." },
            { name: domain, type: 'TXT', value: 'v=spf1 mx -all' }
          ]
          if spam_filter && (value = dkim_record_value(domain))
            records << { name: "#{dkim_selector}._domainkey.#{domain}", type: 'TXT', value: value }
          end
          reports_to = delivery_reports ? report_address(:dmarc, domain) : "postmaster@#{domain}"
          records << { name: "_dmarc.#{domain}", type: 'TXT', value: "v=DMARC1; p=#{dmarc_policy}; rua=mailto:#{reports_to}" }
          records << { name: "_smtp._tls.#{domain}", type: 'TXT', value: "v=TLSRPTv1; rua=mailto:#{report_address(:tls, domain)}" } if delivery_reports
          records + web_records(domain) + groupware_records(domain)
        end
      end

      # The records of a domain for what the web server ({#web_guest})
      # answers: the TLS policy and where it is fetched, and where mail
      # programs ask for the settings (RFC 6186 and the names Thunderbird
      # and Outlook try). A name the web server's guest carries itself
      # (its name or one of its further names, which is how a certificate
      # of its own comes to hold it) already has its address records and
      # gets no CNAME beside them.
      # @return [Array<Hash>]
      def web_records domain
        server = web_guest
        web_host = "#{server&.external_hostname.presence || effective_hostname}."
        carried = [server&.external_hostname, *server&.external_alt_names].compact.map { |name| name.to_s.downcase }
        lead = ->(name) { carried.include?(name.downcase) ? [] : [{ name: name, type: 'CNAME', value: web_host }] }
        records = []
        if tls_policy?
          records << { name: "_mta-sts.#{domain}", type: 'TXT', value: "v=STSv1; id=#{tls_policy_id}" }
          records.concat lead.call("mta-sts.#{domain}")
        end
        if client_setup
          records.concat lead.call("autoconfig.#{domain}")
          records.concat lead.call("autodiscover.#{domain}")
          records << { name: "_autodiscover._tcp.#{domain}", type: 'SRV', value: "0 0 443 #{web_host}" }
          records << { name: "_imaps._tcp.#{domain}", type: 'SRV', value: "0 1 #{IMAPS_PORT} #{effective_hostname}." }
          records << { name: "_submissions._tcp.#{domain}", type: 'SRV', value: "0 1 #{SUBMISSIONS_PORT} #{effective_hostname}." }
          records << { name: "_submission._tcp.#{domain}", type: 'SRV', value: "0 2 #{SUBMISSION_PORT} #{effective_hostname}." }
        end
        records
      end

      # Where a mail program finds the address books and calendars of the
      # users of a domain (RFC 6764): the server as SRV record, the path on
      # it as TXT record, for CardDAV and CalDAV over TLS.
      # @return [Array<Hash>]
      def groupware_records domain
        return [] if groupware_url.blank?

        url = URI.parse(groupware_url)
        path = url.path.presence || '/'
        %w[carddavs caldavs].flat_map do |service|
          name = "_#{service}._tcp.#{domain}"
          [{ name: name, type: 'SRV', value: "0 1 #{url.port} #{url.host.downcase}." }, { name: name, type: 'TXT', value: "path=#{path}" }]
        end
      rescue URI::InvalidURIError
        []
      end

      # @return [String] the password field of a mailbox in Dovecot's user file
      def password_field address
        hash = password_hashes.to_h[self.class.hash_key(address)].to_s
        hash.match?(/\A\{[A-Z0-9.-]+\}[^\s:]+\z/) ? hash : NO_PASSWORD
      end

      # @return [String] the home directory of a mailbox
      def mailbox_home address
        local, domain = address.split('@', 2)
        "#{VMAIL_DIR}/#{domain}/#{local}"
      end

      # @return [Hash{String => Array<String>}] alias => where its mail goes
      def alias_targets
        aliases.to_s.lines.map(&:strip).reject { |line| line.blank? || line.start_with?('#') }.to_h do |line|
          address, targets = line.split(/[\s:,]+/, 2)
          [address.to_s.downcase, targets.to_s.split(/[\s,]+/).map(&:downcase).reject(&:blank?)]
        end
      end

      # Who may send under which address: a mailbox under its own, and under
      # every alias that leads to it (directly or over other aliases).
      # @return [Hash{String => Array<String>}] sender address => mailboxes
      def sender_logins
        logins = mailboxes.to_h { |mailbox| [mailbox, [mailbox]] }
        alias_targets.each_key do |address|
          owners = resolve_alias(address) & mailboxes
          logins[address] = (Array(logins[address]) + owners).uniq if owners.any?
        end
        logins
      end

      def stop_timeout
        30
      end

      def ready?
        monitoring_tcp_open?(guest.private_address, IMAPS_PORT) && monitoring_tcp_open?(guest.private_address, SMTP_PORT)
      end

      # @return [String, nil] where certbot keeps the certificate of the guest
      def certbot_live_dir
        name = guest&.external_hostname.presence
        "/etc/letsencrypt/live/#{name}" if name
      end

      # Puts a renewed certificate in place and has both daemons read it.
      # With {#ssl_certbot} the guest does that itself.
      def update_crt(options = {})
        return if ssl_certbot || !ssl_cert

        puts "  - Updating mail cert #{ssl_cert.name} on guest #{guest.name}" if options[:debug]
        lxc = guest.current_lxd_container.name
        guest.host.exec!("echo #{ssl_cert.crt.to_s.shellescape} | #{guest.host.lxc_bin} file push - #{lxc.shellescape}#{CERT_PATH}", "Failed to copy crt")
        guest.host.exec!("#{guest.host.lxc_bin} exec #{lxc.shellescape} -- sh -c 'systemctl reload dovecot && systemctl reload postfix'", "Failed to reload the mail services")
      end

      private

      # Where an alias ends up, following aliases of aliases; a loop ends
      # where it closes.
      def resolve_alias address, seen = []
        return [] if seen.include?(address)

        alias_targets.fetch(address, []).flat_map do |target|
          alias_targets.key?(target) ? resolve_alias(target, seen + [address]) : [target]
        end.uniq
      end

      def blocked_attachments_must_be_extensions
        bad = blocked_extensions.reject { |ext| ext.match?(EXTENSION_FORMAT) }
        errors.add :blocked_attachments, "holds what is no file extension: #{bad.join(', ')}" if bad.any?
      end

      def screening_lists_must_be_lists
        bad = Array(screening_lists).reject { |list| list.to_s.match?(SCREENING_LIST_FORMAT) }
        errors.add :screening_lists, "holds what is no block list: #{bad.join(', ')}" if bad.any?
      end

      def clear_ssl_cert_for_certbot
        self.ssl_cert_id = nil if ssl_certbot
      end

      def certbot_needs_the_web_server_and_the_name
        return unless ssl_certbot && guest

        unless guest.services.any? { |service| service.is_a?(CloudModel::Services::Nginx) && service.ssl_supported? && service.ssl_certbot? }
          errors.add :ssl_certbot, "needs a web server with Let's Encrypt on the guest: that one asks for the certificate"
          return
        end
        names = [guest.external_hostname, *guest.external_alt_names].compact.map { |name| name.to_s.downcase }
        return if names.include?(effective_hostname.to_s.downcase)

        errors.add :ssl_certbot, "needs #{effective_hostname} as a name of the guest: the certificate holds the names of the guest only"
      end

      def web_answers_need_a_web_server
        return unless web_answers? && guest
        return if web_guest

        errors.add :tls_policy, 'needs a web server: on the guest, or on another guest that answers for this one' if tls_policy?
        errors.add :client_setup, 'needs a web server: on the guest, or on another guest that answers for this one' if client_setup
      end

      def client_token_login_needs_setup_and_tokens
        return unless client_token_login

        errors.add :client_token_login, 'needs the settings for mail programs' unless client_setup
        errors.add :client_token_login, 'needs the login by token' unless oauth2?
      end

      def report_addresses_must_be_free
        taken = report_addresses & (mailboxes + alias_targets.keys)
        errors.add :delivery_reports, "needs #{taken.join(', ')} for itself" if taken.any?
      end

      def ensure_directory_token
        self.directory_url = directory_url.to_s.strip.presence
        self.directory_token = SecureRandom.urlsafe_base64(32) if directory? && directory_token.blank?
      end

      def ensure_notice_token
        self.notice_url = notice_url.to_s.strip.presence
        self.notice_token = SecureRandom.urlsafe_base64(32) if notice? && notice_token.blank?
      end

      def normalize_lists
        self.domains = Array(domains).flat_map { |entry| entry.to_s.split(/[\s,]+/) }.map { |entry| entry.strip.downcase }.reject(&:blank?).uniq
        self.mailboxes = Array(mailboxes).flat_map { |entry| entry.to_s.split(/[\s,]+/) }.map { |entry| entry.strip.downcase }.reject(&:blank?).uniq
        self.hostname = hostname.to_s.strip.downcase.presence
      end

      def address? address
        local, domain = address.to_s.split('@', 2)
        address.to_s.count('@') == 1 && local.to_s.match?(LOCAL_PART_FORMAT) && domain.to_s.match?(DOMAIN_FORMAT)
      end

      def domains_must_be_domains
        bad = domains.reject { |domain| domain.match?(DOMAIN_FORMAT) }
        errors.add :domains, :invalid_domains, names: bad.join(', ') if bad.any?
      end

      def mailboxes_must_be_addresses_of_the_domains
        bad = mailboxes.reject { |mailbox| address?(mailbox) }
        errors.add :mailboxes, :invalid_addresses, names: bad.join(', ') if bad.any?
        foreign = (mailboxes - bad).reject { |mailbox| domains.include?(mailbox.split('@', 2).last) }
        errors.add :mailboxes, :foreign_domain, names: foreign.join(', ') if foreign.any?
      end

      def aliases_must_lead_somewhere
        targets = alias_targets
        bad = targets.reject { |address, list| address?(address) && list.any? && list.all? { |target| address?(target) } }.keys
        errors.add :aliases, :invalid_addresses, names: bad.join(', ') if bad.any?
        foreign = (targets.keys - bad).reject { |address| domains.include?(address.split('@', 2).last) }
        errors.add :aliases, :foreign_domain, names: foreign.join(', ') if foreign.any?
        doubled = targets.keys & mailboxes
        errors.add :aliases, :is_a_mailbox, names: doubled.join(', ') if doubled.any?
      end

      def password_hashes_must_belong_to_mailboxes
        keys = mailboxes.map { |mailbox| self.class.hash_key(mailbox) }
        unknown = password_hashes.to_h.keys - keys
        errors.add :password_hashes, :unknown_mailbox, names: unknown.map { |key| key.gsub('%2E', '.') }.join(', ') if unknown.any?
      end

      def reject_score_must_be_above_junk_score
        return unless spam_junk_score.to_f.positive? && spam_reject_score.to_f.positive?
        errors.add :spam_reject_score, :greater_than, count: spam_junk_score if spam_reject_score.to_f <= spam_junk_score.to_f
      end

      def oauth2_ca_must_be_certificates
        return if oauth2_ca.blank?
        OpenSSL::X509::Certificate.load(oauth2_ca).any? or raise OpenSSL::X509::CertificateError
      rescue OpenSSL::OpenSSLError
        errors.add :oauth2_ca, :invalid
      end

      def login_ban_ignored_must_be_addresses
        bad = Array(login_ban_ignored).reject do |address|
          address.to_s.match?(/\A[0-9a-fA-F.:]+(?:\/\d{1,3})?\z/) && (IPAddr.new(address.to_s) rescue false)
        end
        errors.add :login_ban_ignored, :invalid_networks, names: bad.join(', ') if bad.any?
      end

      def virus_scan_needs_the_filter
        errors.add :virus_scan, :needs_spam_filter if virus_scan && !spam_filter
      end

      def guest_os_must_ship_dovecot_2_4
        os = guest&.os_version
        return if os.blank? || OS_VERSIONS.include?(CloudModel::ComponentPlatforms.os_key(os))

        errors.add :base, :mail_needs_dovecot_2_4, os: os, oses: OS_VERSIONS.join(', ')
      end

      def mailbox_quota_must_be_a_size
        errors.add :mailbox_quota, :format if @mailbox_quota_unreadable || (mailbox_quota && mailbox_quota <= 0)
      end

      def guest_must_have_a_hostname
        return unless guest
        errors.add :hostname, :blank if effective_hostname.blank?
      end
    end
  end
end
