require "digest"
require "base64"

class CloudImportsController < ApplicationController
  before_action :set_provider
  before_action :set_dataset, except: :callback
  before_action :disable_caching

  rescue_from CloudImports::Error do |error|
    Rails.logger.warn("#{provider_name} import #{action_name} failed: #{error.message}")
    if action_name == "callback"
      @oauth_error = error.message
      render :callback, status: :unprocessable_content
    else
      render json: { error: error.message }, status: :unprocessable_content
    end
  end

  rescue_from CanCan::AccessDenied do
    render json: { error: "Only curators can access cloud imports during this pilot." }, status: :forbidden
  end

  def authorize
    ensure_importable!
    if @provider == "box" && !StorageManager.instance.draft_root.is_a?(MedusaStorage::Root::S3)
      raise CloudImports::Error, "Box imports require S3-backed draft storage."
    end
    client_class.ensure_configured!
    state = SecureRandom.hex(32)
    redirect_uri = cloud_import_callback_url(provider: @provider)
    flow = { state: state, dataset_id: @dataset.id, user_id: current_user.id,
             expires_at: 10.minutes.from_now.to_i, redirect_uri: redirect_uri }
    if @provider == "google_drive"
      verifier = SecureRandom.urlsafe_base64(64)
      flow[:verifier] = verifier
      challenge = Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false)
      url = GoogleDrive::Client.oauth_client(redirect_uri: redirect_uri).authorization_uri(
        state: state, access_type: "offline", prompt: "consent", code_challenge: challenge, code_challenge_method: "S256"
      ).to_s
    else
      query = URI.encode_www_form(response_type: "code", client_id: client_class.settings[:client_id],
                                  redirect_uri: redirect_uri, state: state, scope: "root_readwrite")
      url = "https://account.box.com/api/oauth2/authorize?#{query}"
    end
    session[oauth_key] = flow
    render json: { authorization_url: url }
  end

  def callback
    flow = session.delete(oauth_key)&.with_indifferent_access
    unless flow && current_user && flow[:user_id] == current_user.id &&
        flow[:expires_at].to_i > Time.current.to_i &&
        ActiveSupport::SecurityUtils.secure_compare(flow[:state].to_s, params[:state].to_s)
      raise CloudImports::Error, "Authorization could not be verified. Close this window and try again."
    end
    @dataset = Dataset.find(flow[:dataset_id])
    authorize! :manage, @dataset
    ensure_importable!
    raise CloudImports::Error, "Authorization was cancelled or denied." if params[:error].present? || params[:code].blank?

    tokens = if @provider == "google_drive"
      client = GoogleDrive::Client.exchange_code(code: params[:code], redirect_uri: flow[:redirect_uri], verifier: flow[:verifier])
      { "access_token" => client.access_token, "refresh_token" => client.refresh_token, "expires_at" => client.expires_at&.to_i }
    else
      result = BoxStorage::Client.token_request(grant_type: "authorization_code", code: params[:code], redirect_uri: flow[:redirect_uri])
      { "access_token" => result["access_token"], "refresh_token" => result["refresh_token"],
        "expires_at" => Time.current.to_i + result.fetch("expires_in").to_i }
    end
    record = CloudConnection.transaction do
      connection = CloudConnection.create!(provider: @provider, user: current_user, dataset: @dataset, expires_at: 24.hours.from_now)
      connection.store_tokens!(tokens)
      connection
    end
    session[connections_key] ||= {}
    old_id = session[connections_key][@dataset.id.to_s]
    session[connections_key][@dataset.id.to_s] = record.id
    CloudConnection.find_by(id: old_id, user: current_user)&.release_if_unused!
    @oauth_success = true
    render :callback
  end

  def picker
    ensure_importable!
    client_class.ensure_configured!
    data = if @provider == "google_drive"
      { access_token: connection.access_token, api_key: client_class.settings[:api_key],
        app_id: client_class.settings[:project_number].to_s }
    else
      { access_token: client_class.new(connection).picker_token }
    end
    render json: data
  end

  def preview
    ensure_importable!
    metadata = client_class.validate_metadata!(client_class.new(connection).metadata(params[:file_id]))
    if @dataset.datafiles.where(binary_name: metadata.fetch("name")).exists?
      raise CloudImports::Error, "A file with this name already exists in the dataset."
    end
    selection_id = SecureRandom.hex(16)
    session[selection_key] = { id: selection_id, dataset_id: @dataset.id, connection_id: connection.id, metadata: metadata }
    render json: { selection_id: selection_id, name: metadata.fetch("name"), size: metadata.fetch("size").to_i }
  end

  def create
    selection = session[selection_key]&.with_indifferent_access
    unless selection && selection[:dataset_id] == @dataset.id && selection[:connection_id] == connection.id &&
        selection[:id] == params[:selection_id]
      raise CloudImports::Error, "Select and confirm a file first."
    end
    import = CloudImport.enqueue!(dataset: @dataset, user: current_user, connection: connection,
                                  metadata: selection.fetch(:metadata).to_h)
    session.delete(selection_key)
    render json: import.status_payload, status: :accepted
  end

  def index
    imports = @dataset.cloud_imports.where(provider: @provider)
    recent = imports.order(created_at: :desc).limit(20).select(:id)
    visible = imports.where(status: CloudImports::ACTIVE_STATUSES).or(imports.where(id: recent))
    render json: visible.order(created_at: :desc).map(&:status_payload)
  end

  def disconnect
    connection.release_if_unused!
    session.delete(selection_key)
    session[connections_key]&.delete(@dataset.id.to_s)
    head :no_content
  end

  def destroy
    import = @dataset.cloud_imports.where(provider: @provider).find(params[:id])
    import.with_lock do
      import.update!(status: "cancelled", error_message: "The import was cancelled.") if import.active?
    end
    import.abort_s3_upload! unless import.status == "complete"
    import.remove_staging_file! unless import.status == "complete"
    import.cloud_connection.release_if_unused!
    render json: import.status_payload
  end

  def dismiss
    import = @dataset.cloud_imports.where(provider: @provider).find(params[:id])
    import.with_lock do
      raise CloudImports::Error, "Cancel the import before removing its notice." if import.active?
      import.destroy!
    end
    import.cloud_connection.release_if_unused!
    head :no_content
  end

  private

  def set_provider
    @provider = params[:provider]
  end

  def set_dataset
    @dataset = Dataset.find_by!(key: params[:dataset_key])
    authorize! :manage, @dataset
    ensure_importable!
  end

  def ensure_importable!
    CloudImports.ensure_importable!(@dataset, current_user, provider: provider_name)
  end

  def provider_name
    @provider == "box" ? "Box" : "Google Drive"
  end

  def client_class
    @provider == "box" ? BoxStorage::Client : GoogleDrive::Client
  end

  def connection
    id = session.fetch(connections_key, {})[@dataset.id.to_s]
    @connection ||= CloudConnection.find_by(id: id, user: current_user, dataset: @dataset, provider: @provider)
    raise CloudImports::Error, "Authorize #{provider_name} before selecting a file." unless @connection
    @connection
  end

  def oauth_key = "cloud_oauth_#{@provider}"
  def connections_key = "cloud_connections_#{@provider}"
  def selection_key = "cloud_selection_#{@provider}"

  def disable_caching
    response.headers["Cache-Control"] = "no-store"
    response.headers["Referrer-Policy"] = "no-referrer"
  end
end
