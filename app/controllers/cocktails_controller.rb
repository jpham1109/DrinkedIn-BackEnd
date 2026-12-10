# frozen_string_literal: true

class CocktailsController < ApplicationController
  include CocktailLookup

  # ai/v1-redesign-plan.md's editorial-authorization workstream
  # (2026-11-18) — replaces the old owner-based require_login +
  # require_cocktail_owner pair. Kinpour's catalog is editor-managed,
  # not self-service: there is no remaining case where an ordinary
  # submitter may create, edit, or delete a cocktail record.
  # Every action here can return a draft to an editor (reads, and since
  # the BE-1 independent review also the editorial writes), so all of
  # them are no-store for an editor. See EditorCacheControl.
  no_store_for_editors
  before_action :require_editor, only: %i[create update destroy publish unpublish]
  before_action :find_cocktail, only: %i[show update destroy publish unpublish]
  # Publication-lifecycle workstream (2026-11-18) — a draft requested by
  # a non-editor gets 404, never 403, so a non-editor can't distinguish
  # "doesn't exist" from "exists but is a draft." Declared after
  # find_cocktail so @cocktail is loaded first.
  before_action :require_published_or_editor, only: %i[show]
  before_action :convert_to_array, only: %i[create update]
  wrap_parameters :cocktail, include: %i[name description execution ingredients category image]

  def index
    cocktails = Cocktail.includes(:category, :submitted_by, :creator_user, image_attachment: :blob)
                        .order(created_at: :desc)
    # Explicit scope, not a default_scope — see Cocktail.published.
    # Authorized editors see drafts too, through this same endpoint.
    cocktails = cocktails.published unless current_user&.editor?
    render_collection(cocktails)
  end

  def show
    render_success(@cocktail)
  end

  # Editor-only, server-generated timestamp — never a client-supplied
  # published_at (see cocktail_params). Idempotent: publishing an
  # already-published cocktail doesn't bump its timestamp. Triggers
  # Cocktail's publish-gated validations (creator attribution + recipe
  # completeness).
  def publish
    save_under_row_lock { @cocktail.published_at ||= Time.current }
  end

  def unpublish
    save_under_row_lock { @cocktail.published_at = nil }
  end

  def create
    cocktail = Cocktail.new(cocktail_params.except(:photo))
    cocktail.submitted_by_id = current_user.id
    cocktail.category_id = cocktail_params[:category_id]
    cocktail.ingredients = @ingredients_array

    if cocktail_params[:photo].present?
      upload_errors = cocktail.image_upload_errors(cocktail_params[:photo])
      return render_upload_errors(upload_errors) if upload_errors.any?

      cocktail.attach_image(cocktail_params[:photo])
    end

    if cocktail.save
      ProcessImageVariantJob.perform_later(cocktail) if cocktail_params[:photo].present?
      render_success(cocktail, status: :created)
    else
      render_validation_errors(cocktail)
    end
  end

  def update
    photo = cocktail_params[:photo]
    if photo.present?
      # Checks only the uploaded file itself, so it runs before taking
      # the row lock rather than holding the lock for a rejected upload.
      upload_errors = @cocktail.image_upload_errors(photo)
      return render_upload_errors(upload_errors) if upload_errors.any?
    end

    saved = save_under_row_lock do
      updated_params = cocktail_params.except(:photo)
      updated_params[:ingredients] = @ingredients_array if cocktail_params[:ingredients].present?
      @cocktail.assign_attributes(updated_params)
      @cocktail.attach_image(photo) if photo.present?
    end
    ProcessImageVariantJob.perform_later(@cocktail) if saved && photo.present?
  end

  # ai/editorial-controls-plan.md §2.6 (BE-1) — only an unpublished
  # cocktail with no Like rows may be deleted. Checked against real
  # rows, never likes_count (never backfilled, so unreliable). Enforced
  # here rather than in a model callback so DELETE /me's
  # `User#cocktails dependent: :destroy` cascade is unchanged.
  #
  # The check and the delete run under one row lock (see
  # save_under_row_lock), the same lock LikesController#create takes, so
  # neither a concurrent publish nor a concurrent like can land between
  # the check and the delete.
  def destroy
    refusal = @cocktail.with_lock { deletion_refusal || (@cocktail.destroy! && nil) }
    return render_deletion_refusal(refusal) if refusal

    head :no_content
  rescue ActiveRecord::RecordNotFound
    # Deleted by a concurrent request between find_cocktail and the lock.
    render_not_found
  rescue ActiveRecord::RecordNotDestroyed
    render_deletion_refusal("This cocktail can't be deleted.")
  end

  private

  # submitted_by_id and published_at are deliberately absent — the
  # former is always server-derived from current_user (never
  # client-supplied, never mutable after creation, see #create above);
  # the latter is only ever changed via the dedicated #publish/
  # #unpublish actions, never through this general-purpose update.
  #
  # id is deliberately absent too (BE-1 independent review, finding 1):
  # the database generates it on create and the route supplies it on
  # update. Permitting it let an update rewrite the primary key, which
  # breaks URLs and silently orphans likes (no foreign key). The current
  # frontend's edit form sends id only as a top-level field, for the
  # URL, which this never read.
  #
  # ingredients is permitted both as a scalar (the legacy comma-separated
  # string the current frontend sends) and as an array of strings
  # (ai/decisions.md #38 item 2), e.g. multipart `cocktail[ingredients][]`.
  def cocktail_params
    params.require(:cocktail).permit(
      :name, :description, :execution, :ingredients, :category_id, :photo,
      :creator_user_id, :creator_name, :creator_unknown, ingredients: []
    )
  end

  # Legacy string: split on commas exactly as before (unchanged
  # behavior). Array: each entry is one ingredient — order kept, commas
  # inside an entry kept, surrounding whitespace trimmed, blank entries
  # dropped. No further normalization.
  def convert_to_array
    raw = cocktail_params[:ingredients]
    @ingredients_array = case raw
                         when String then raw.split(',').map(&:strip)
                         when Array then raw.map { |entry| entry.to_s.strip }.reject(&:empty?)
                         else raw
                         end
  end

  # Called under the row lock: published? is fresh, and likes.exists?
  # counts real rows (never likes_count). nil means deletable.
  def deletion_refusal
    return "Published cocktails can't be deleted. Unpublish it first." if @cocktail.published?

    "This cocktail has likes, so it can't be deleted." if @cocktail.likes.exists?
  end

  def render_deletion_refusal(message)
    render_error(code: 'deletion_not_allowed', message:, status: :unprocessable_entity)
  end

  # ai/editorial-controls-plan.md §2.6 (BE-1) — every write that a
  # publication or deletion rule depends on (publish, unpublish, update,
  # destroy, and LikesController#create) holds a row lock on the
  # cocktail from its check to its write. with_lock re-reads the row
  # under SELECT ... FOR UPDATE inside a transaction, so validations
  # (including the publish-gated ones) run against current data, not the
  # copy find_cocktail loaded. Changes are applied inside the block
  # because a record can't be locked with unsaved changes.
  def save_under_row_lock
    saved = @cocktail.with_lock do
      yield
      @cocktail.save
    end
    saved ? render_success(@cocktail) : render_validation_errors(@cocktail)
    saved
  rescue ActiveRecord::RecordNotFound
    # Deleted by a concurrent request between find_cocktail and the lock.
    render_not_found
    false
  end
end
