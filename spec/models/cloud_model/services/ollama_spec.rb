# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Services::Ollama do
  let(:guest) { CloudModel::Guest.new name: 'guest06' }
  subject { CloudModel::Services::Ollama.new }

  before do
    allow(subject).to receive(:guest).and_return guest
  end

  it { expect(subject).to be_a CloudModel::Services::Base }
  it { expect(subject).to have_field(:port).of_type(Integer).with_default_value_of 11434 }
  it { expect(subject).to have_field(:ollama_version).of_type(String) }
  it { expect(subject).to have_field(:models).of_type(Array).with_default_value_of [] }
  it { expect(subject).to have_field(:custom_models).of_type(Hash).with_default_value_of({}) }
  it { expect(subject).to have_field(:keep_alive).of_type(String).with_default_value_of '30m' }
  it { expect(subject.kind).to eq :ollama }
  it { expect(subject.allow_public_service?).to eq false }
  it { expect(subject.local_url).to eq 'http://127.0.0.1:11434' }

  describe 'components_needed' do
    it { expect(subject.components_needed).to eq [:"ollama@0.40.19"] }

    it 'should pin the release set on the service' do
      subject.ollama_version = '0.41.0'
      expect(subject.components_needed).to eq [:"ollama@0.41.0"]
    end
  end

  describe 'models_string' do
    it 'should split lines, commas and spaces and drop duplicates' do
      subject.models_string = "qwen3:8b\ngemma3:4b, qwen3:8b  llama3.2:3b\n"
      expect(subject.models).to eq %w[qwen3:8b gemma3:4b llama3.2:3b]
      expect(subject.models_string).to eq "qwen3:8b\ngemma3:4b\nllama3.2:3b"
    end
  end

  describe 'models_to_pull' do
    it 'should add the FROM models of the custom models, but not custom models themselves' do
      subject.models = %w[qwen3:8b]
      subject.custom_models = {
        'persona' => "FROM gemma3:4b\nSYSTEM \"\"\"Be brief.\"\"\"",
        'persona-short' => "from persona\nPARAMETER num_ctx 2048"
      }
      expect(subject.models_to_pull).to eq %w[qwen3:8b gemma3:4b]
    end
  end

  describe 'environment' do
    it 'should bind to localhost, keep models in the data directory and switch cloud features off' do
      expect(subject.environment).to eq(
        'OLLAMA_HOST' => '127.0.0.1:11434',
        'OLLAMA_MODELS' => '/var/lib/ollama/models',
        'OLLAMA_KEEP_ALIVE' => '30m',
        'OLLAMA_NO_CLOUD' => '1'
      )
    end

    it 'should pass context length and parallel requests when set' do
      subject.context_length = 8192
      subject.num_parallel = 2
      expect(subject.environment).to include('OLLAMA_CONTEXT_LENGTH' => '8192', 'OLLAMA_NUM_PARALLEL' => '2')
    end
  end

  describe 'validation' do
    it { expect(subject).to be_valid }

    it 'should refuse invalid model names' do
      subject.models = ['qwen3:8b', 'Bad Name']
      expect(subject).not_to be_valid
      expect(subject.errors[:models]).to include 'contains invalid model names: Bad Name'
    end

    it 'should need a FROM line in every Modelfile' do
      subject.custom_models = { 'persona' => 'SYSTEM "hi"' }
      expect(subject).not_to be_valid
      expect(subject.errors[:custom_models]).to include 'needs a FROM line in the Modelfile of: persona'
    end

    it 'should refuse a keep alive Ollama does not understand' do
      subject.keep_alive = 'forever'
      expect(subject).not_to be_valid
      subject.keep_alive = '-1'
      expect(subject).to be_valid
    end

    it 'should refuse a host Ollama publishes no build for' do
      allow(guest).to receive(:host).and_return CloudModel::Host.new(arch: 'MOS6502')
      expect(subject).not_to be_valid
      expect(subject.errors[:base]).to include 'Ollama publishes Linux builds for amd64, arm64 only, this host is MOS6502'
    end
  end

  describe 'service_status' do
    it 'should list the present models and warn about missing ones' do
      subject.models = %w[qwen3:8b gemma3:4b]
      subject.custom_models = { 'persona' => 'FROM qwen3:8b' }
      allow(guest).to receive(:exec).and_return [true, { models: [{ name: 'qwen3:8b' }, { name: 'persona:latest' }] }.to_json]
      expect(subject.service_status).to eq(
        models: ['qwen3:8b', 'persona:latest'],
        key: :models_missing, error: 'Not present (yet): gemma3:4b', severity: :warning
      )
    end

    it 'should be critical when the API does not answer' do
      allow(guest).to receive(:exec).and_return [false, 'curl: (7) Failed to connect']
      expect(subject.service_status).to eq(key: :not_reachable, error: 'curl: (7) Failed to connect', severity: :critical)
    end
  end
end
