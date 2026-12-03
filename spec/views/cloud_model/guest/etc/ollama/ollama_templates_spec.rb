require 'spec_helper'

RSpec.describe 'ollama guest templates', type: :view do
  let(:guest) { CloudModel::Guest.new name: 'guest06' }
  let(:model) do
    CloudModel::Services::Ollama.new models: %w[qwen3:8b], context_length: 8192,
      custom_models: { 'team/persona' => "FROM gemma3:4b\nSYSTEM hi" }
  end
  let(:worker) { CloudModel::Workers::Services::OllamaWorker.new double(guest: guest), model }

  before do
    allow(guest).to receive(:host).and_return double
    allow(model).to receive(:guest).and_return guest
  end

  def render_template name, locals = {}
    render template: "cloud_model/guest/#{name}", locals: { guest: guest, model: model }.merge(locals)
    rendered
  end

  it 'renders the server environment' do
    expect(render_template('etc/default/ollama').lines.map(&:strip)).to include(
      'OLLAMA_HOST=127.0.0.1:11434', 'OLLAMA_MODELS=/var/lib/ollama/models', 'OLLAMA_KEEP_ALIVE=30m',
      'OLLAMA_NO_CLOUD=1', 'OLLAMA_CONTEXT_LENGTH=8192'
    )
  end

  it 'renders a model sync that waits for the server, pulls and creates every model' do
    script = render_template('usr/local/sbin/ollama-models', worker: worker)
    expect(script).to start_with "#!/bin/sh\n"
    expect(script).to include 'export OLLAMA_HOST=127.0.0.1:11434'
    expect(script).to include 'until /usr/local/bin/ollama list'
    expect(script).to include '/usr/local/bin/ollama pull qwen3:8b ||'
    expect(script).to include '/usr/local/bin/ollama pull gemma3:4b ||'
    expect(script).to include '/usr/local/bin/ollama create team/persona -f /etc/ollama/modelfiles/team_persona.Modelfile ||'
    expect(script.index('pull gemma3:4b')).to be < script.index('create team/persona')
    expect(script).to end_with "exit $failed\n"
  end

  it 'renders a valid shell script' do
    script = render_template('usr/local/sbin/ollama-models', worker: worker)
    Tempfile.create(['ollama-models', '.sh']) do |f|
      f.write script
      f.flush
      expect(system('sh', '-n', f.path)).to eq true
    end
  end

  it 'runs the model sync as the service user after the server' do
    unit = render_template('etc/systemd/system/ollama_models_service')
    expect(unit).to include "After=ollama.service\nRequires=ollama.service"
    expect(unit).to include 'User=ollama'
    expect(unit).to include 'ExecStart=/usr/local/sbin/ollama-models'
  end
end
