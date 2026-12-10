# frozen_string_literal: true

class LikesController < ApplicationController
  # GET /likes includes likes on drafts for an editor. See
  # EditorCacheControl.
  no_store_for_editors only: :index
  before_action :require_login, only: %i[create destroy]
  before_action :find_like, only: %i[destroy]
  before_action :require_like_owner, only: %i[destroy]

  def index
    @likes = Like.order(:id).includes(%i[liked_cocktail liker])
    # ai/v1-redesign-plan.md's publication-lifecycle workstream
    # (2026-11-18) — a like on a draft cocktail must not surface
    # through this public collection for a non-editor. The Like row
    # itself is never touched by publish/unpublish — only this
    # read-time scope changes, so a like survives an unpublish and
    # reappears here if the cocktail is republished.
    @likes = @likes.joins(:liked_cocktail).merge(Cocktail.published) unless current_user&.editor?
    render json: @likes
  end

  # Looks up the cocktail first so a non-editor can't like (or confirm
  # the existence of) a draft by directly supplying its id — same
  # concealment rule as CocktailsController#show, never a 403 here
  # either.
  #
  # ai/editorial-controls-plan.md §2.6 (BE-1) — no new likes on an
  # unpublished cocktail, for editors too (editors get 422 rather than
  # 404, since they can see the draft). The published check and the
  # insert run under the cocktail's row lock, the same lock
  # CocktailsController#destroy/#unpublish take, so the cocktail can't
  # be unpublished and deleted between the check and the insert (which
  # would leave an orphaned like; likes has no foreign key to stop it).
  # Unliking (#destroy) is deliberately unrestricted.
  def create
    cocktail = Cocktail.find_by(id: params['liked_cocktail_id'])
    return render_cocktail_not_found unless cocktail && (cocktail.published? || current_user&.editor?)

    @like = like_if_published(cocktail)
    return render json: @like if @like

    render_unpublished_refusal
  rescue ActiveRecord::RecordNotFound
    # Deleted by a concurrent request between the lookup and the lock.
    render_cocktail_not_found
  end

  def destroy
    @like.destroy!
    render json: {}, status: :no_content
  end

  private

  def render_cocktail_not_found
    render_error(code: 'not_found', message: 'Cocktail not found.', status: :not_found)
  end

  # with_lock re-reads the cocktail under SELECT ... FOR UPDATE, so
  # published? reflects committed state at the moment of the insert.
  # Returns nil when the cocktail is unpublished.
  def like_if_published(cocktail)
    cocktail.with_lock do
      Like.create(liker_id: current_user.id, liked_cocktail_id: cocktail.id) if cocktail.published?
    end
  end

  # Editors can see the draft, so they're told why; anyone else gets the
  # same concealing 404 as for a missing cocktail.
  def render_unpublished_refusal
    return render_cocktail_not_found unless current_user&.editor?

    render_error(code: 'cocktail_not_published', message: 'Only published cocktails can be liked.',
                 status: :unprocessable_entity)
  end

  def find_like
    @like = Like.find(params[:id])
  end

  def require_like_owner
    render json: { error: 'Forbidden' }, status: :forbidden unless @like.liker_id == current_user.id
  end
end
