require 'fileutils'
require 'socket'

module CloudModel
  module Workers
    # Worker that rotates the SSH root key used by CloudModel to access hosts
    # (`CloudModel.config.ssh_key_file`).
    #
    # Generates a new ed25519 pair beside the current key, adds its public
    # half to every host's `authorized_keys`, switches the controller to the
    # new key, checks that every host accepts it and only then takes the old
    # public key out again and deletes the old pair.
    #
    # Only the root key is touched: other files in the key directory and other
    # lines in `authorized_keys` (the host-to-host ZFS sync key, for one) stay
    # as they are. A host that cannot be reached stops the rotation before the
    # switch, so no host is left with the old key only.
    #
    # A second controller that shares the key (a standby admin server) has to
    # be given the new key file by hand; this worker only knows its own disk.
    class KeysWorker < BaseWorker
      AUTHORIZED_KEYS = '/root/.ssh/authorized_keys'

      def initialize
        @host = MockHost.new
        @hosts = CloudModel::Host.all
      end

      def key_file
        CloudModel.config.ssh_key_file
      end

      def new_key_pair
        @new_key_pair ||= CloudModel::SshKeyPair.new "#{key_file}.new",
          type: 'ed25519',
          comment: "cloudmodel@#{Socket.gethostname} #{Time.now.strftime '%Y-%m'}"
      end

      def create_ssh_priv_key
        FileUtils.rm_f [new_key_pair.private_key_file, new_key_pair.public_key_file]
        new_key_pair.ensure!
      end

      def read_ssh_pub_keys
        @new_public_key = new_key_pair.public_key
        @old_public_key = if File.exist? "#{key_file}.pub"
          File.read("#{key_file}.pub").strip
        else
          local_exec!("ssh-keygen -y -f #{key_file.shellescape}", 'Failed to read the public half of the current key').strip
        end

        if key_blob(@old_public_key) == key_blob(@new_public_key)
          raise 'The new key is the current key: nothing to rotate'
        end
      end

      # The base64 body of a public key line: what identifies the key in
      # authorized_keys, whatever options stand before it or comment after it.
      def key_blob public_key
        public_key.to_s.split[1].to_s
      end

      def add_new_ssh_key(host)
        blob = key_blob(@new_public_key).shellescape
        host.exec! "mkdir -p /root/.ssh && touch #{AUTHORIZED_KEYS} && " +
          "(grep -qF #{blob} #{AUTHORIZED_KEYS} || " +
          "{ [ -z \"$(tail -c1 #{AUTHORIZED_KEYS})\" ] || echo >> #{AUTHORIZED_KEYS}; " +
          "/bin/echo #{@new_public_key.shellescape} >> #{AUTHORIZED_KEYS}; })",
          'Failed to add the new key to authorized_keys'
      end

      def update_ssh_priv_key
        @old_key_file = "#{key_file}.old-#{Time.now.strftime '%Y%m%d%H%M%S'}"

        File.rename key_file, @old_key_file
        File.rename "#{key_file}.pub", "#{@old_key_file}.pub" if File.exist? "#{key_file}.pub"
        File.rename new_key_pair.private_key_file, key_file
        File.rename new_key_pair.public_key_file, "#{key_file}.pub"
        File.chmod 0600, key_file
      end

      # Opens a fresh session, so the check really runs with the new key and
      # not over a connection the old key opened.
      def verify_new_ssh_key(host)
        connection = host.ssh_connections.delete host.id
        begin
          connection.close if connection
        rescue StandardError
          nil
        end
        host.exec! 'true', 'The new key is not accepted'
      end

      def remove_old_ssh_key(host)
        old_blob = key_blob(@old_public_key)
        new_blob = key_blob(@new_public_key)
        raise 'No old key to remove' if old_blob.empty? or old_blob == new_blob

        rotated = "#{AUTHORIZED_KEYS}.rotate"
        host.exec! "grep -vF #{old_blob.shellescape} #{AUTHORIZED_KEYS} > #{rotated}; " +
          "grep -qF #{new_blob.shellescape} #{rotated} && chmod 600 #{rotated} && mv #{rotated} #{AUTHORIZED_KEYS}",
          'Failed to remove the old key from authorized_keys'
      end

      def remove_old_key_files
        return unless @old_key_file
        FileUtils.rm_f [@old_key_file, "#{@old_key_file}.pub"]
      end

      def renew options = {}
        build_start_at = Time.now

        steps = [
          ['Exchange SSH root keys', [
            ['Generate new key', :create_ssh_priv_key],
            ['Read public keys', :read_ssh_pub_keys, on_skip: :read_ssh_pub_keys],
            ['Add new key to accept keys on', :add_new_ssh_key, each: @hosts],
            ['Change to use new key', :update_ssh_priv_key],
            ['Check the new key on', :verify_new_ssh_key, each: @hosts],
            ['Remove old key from ssh accept keys on', :remove_old_ssh_key, each: @hosts],
            ['Delete the old key', :remove_old_key_files]
          ]]
        ]

        run_steps :deploy, steps, options

        puts "Finished renew keys in #{distance_of_time_in_words_to_now build_start_at}"
      end
    end
  end
end
