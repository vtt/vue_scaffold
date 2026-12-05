# Importing tasks is a file upload: one task name per line.
class ProjectsController < ApplicationController
  include VueScaffold::Authentication
  include VueScaffold::Controller

  def import
    file = params['files']&.first
    return render(json: @json, status: :unprocessable_entity) unless @record && file
    names = File.readlines(file.tempfile.path, chomp: true).map(&:strip).reject(&:empty?)
    names.each { |name| @record.tasks.find_or_create_by!(name: name) }
    render json: @json.merge('_refresh_' => true, '_message_' => { css_class: 'is-success', text: "#{names.size} imported" }), status: :ok
  end

  def brief = send_data("Brief: #{@record.name}", filename: 'brief.txt')

  def raw = send_data(@record.attributes.to_json, filename: 'raw.json')
end
