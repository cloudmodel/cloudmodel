# A correction of how a {CloudModel::Services::Fleet} server matches a piece
# of software to a product of the vulnerability database (CPE).
#
# Fleet guesses vendor and product from the software's name and gets some of
# them wrong: a package named like another vendor's product inherits that
# product's CVEs. Fleet corrects such cases with a list of translations it
# downloads from its vendor; the entries kept here are put in front of that
# list in the guest (the first entry that matches wins), see
# {CloudModel::Services::Fleet#cpe_translations}.
#
# An entry names the software ({#software_name}, {#bundle_identifier},
# {#software_source}; all given ones have to match) and says what to do with
# it: {#skip} takes it out of the vulnerability matching, {#vendor} and
# {#product} match it to that product instead.
class CloudModel::Services::Fleet::CpeTranslation
  include Mongoid::Document
  include Mongoid::Timestamps

  # Common inventory sources of Fleet's software table, offered as choices;
  # any other source name of Fleet is accepted as well.
  SOURCES = %w[
    apps programs homebrew_packages deb_packages rpm_packages python_packages npm_packages
    vscode_extensions chrome_extensions firefox_addons safari_extensions ie_extensions
    chocolatey_packages pkg_packages portage_packages pacman_packages atom_packages
  ].freeze

  # @!attribute [rw] software_name
  #   @return [String, nil] name of the software as Fleet lists it; a value
  #     enclosed in slashes is a regular expression (Go syntax)
  field :software_name, type: String

  # @!attribute [rw] bundle_identifier
  #   @return [String, nil] bundle identifier of a macOS app; a value
  #     enclosed in slashes is a regular expression
  field :bundle_identifier, type: String

  # @!attribute [rw] software_source
  #   @return [String, nil] inventory source the entry is limited to (e.g.
  #     one of {SOURCES}); blank matches every source
  field :software_source, type: String

  # @!attribute [rw] skip
  #   @return [Boolean] report no vulnerabilities of the vulnerability
  #     database for the software
  field :skip, type: Mongoid::Boolean, default: false

  # @!attribute [rw] vendor
  #   @return [String, nil] CPE vendor to match the software to
  field :vendor, type: String

  # @!attribute [rw] product
  #   @return [String, nil] CPE product to match the software to
  field :product, type: String

  # @!attribute [rw] note
  #   @return [String, nil] why the entry exists (not sent to Fleet)
  field :note, type: String

  embedded_in :service, class_name: "::CloudModel::Services::Fleet"

  validates :software_source, format: { with: /\A[a-z][a-z0-9_]*\z/ }, allow_blank: true
  validates :vendor, :product, format: { with: /\A[a-z0-9._\-+]+\z/ }, allow_blank: true
  validate :names_a_software
  validate :says_what_to_do
  validate :patterns_compile

  # @return [Boolean] whether a matcher is a regular expression
  def self.pattern? value
    value.to_s.length > 2 && value.to_s.start_with?('/') && value.to_s.end_with?('/')
  end

  # @return [Hash] the entry in the format of Fleet's translations file
  def to_entry
    software = {}
    software['name'] = [software_name] if software_name.present?
    software['bundle_identifier'] = [bundle_identifier] if bundle_identifier.present?
    software['source'] = [software_source] if software_source.present?

    filter = if skip
      { 'skip' => true }
    else
      { 'product' => [product], 'vendor' => [vendor] }.select { |_, v| v.first.present? }
    end

    { 'software' => software, 'filter' => filter }
  end

  # @return [String] what the entry matches, for lists
  def matcher
    [software_name, bundle_identifier, software_source].select(&:present?).join(' · ')
  end

  private

  def names_a_software
    errors.add :software_name, :blank if software_name.blank? && bundle_identifier.blank?
  end

  def says_what_to_do
    errors.add :product, :blank if !skip && product.blank?
  end

  # Fleet compiles the patterns with Go's regexp; one that does not compile
  # makes it drop the translations of the whole run. Ruby's syntax is close
  # enough to catch typos, look-arounds and back-references are refused
  # because Go has none.
  def patterns_compile
    { software_name: software_name, bundle_identifier: bundle_identifier }.each do |attr, value|
      next unless self.class.pattern? value
      source = value[1..-2]
      begin
        Regexp.new source.sub(/\A\(\?i\)/, '')
      rescue RegexpError
        errors.add attr, :invalid
        next
      end
      errors.add attr, :invalid if source.match?(/\(\?<?[=!]|\\[1-9]/)
    end
  end
end
