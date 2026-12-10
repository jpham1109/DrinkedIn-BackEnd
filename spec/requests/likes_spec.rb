require 'rails_helper'

RSpec.describe 'Likes', type: :request do
  describe 'POST /likes' do
    let(:user) { create(:user) }
    let(:cocktail) { create(:cocktail, :published, creator_unknown: true) }

    context 'when unauthenticated' do
      it 'returns 401' do
        post '/likes', params: { liked_cocktail_id: cocktail.id }
        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when authenticated' do
      it 'creates a like as current_user' do
        post '/likes', params: { liked_cocktail_id: cocktail.id }, headers: auth_headers_for(user)
        expect(response).to have_http_status(:ok)
        expect(Like.last.liker_id).to eq(user.id)
      end

      it 'ignores a spoofed liker_id param' do
        other_user = create(:user)
        post '/likes', params: { liker_id: other_user.id, liked_cocktail_id: cocktail.id },
                       headers: auth_headers_for(user)
        expect(Like.last.liker_id).to eq(user.id)
      end
    end

    # ai/v1-redesign-plan.md's publication-lifecycle workstream
    # (2026-11-18) — a non-editor can't like, or confirm the existence
    # of, a draft by directly supplying its id. 404, never 403.
    context 'when the cocktail is a draft' do
      let(:draft) { create(:cocktail) }

      it 'returns 404 for a non-editor' do
        post '/likes', params: { liked_cocktail_id: draft.id }, headers: auth_headers_for(user)
        expect(response).to have_http_status(:not_found)
        body = JSON.parse(response.body)
        expect(body['errors'][0]['code']).to eq('not_found')
      end

      # ai/editorial-controls-plan.md §2.6 (BE-1) — no new likes on
      # drafts, editors included. Editors can see the draft, so they get
      # an explanatory 422 rather than the concealing 404.
      it 'refuses an editor with 422 cocktail_not_published and creates no like' do
        expect do
          post '/likes', params: { liked_cocktail_id: draft.id }, headers: auth_headers_for(create(:user, :editor))
        end.not_to change(Like, :count)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(JSON.parse(response.body)['errors'][0]['code']).to eq('cocktail_not_published')
      end

      it 'creates no like for a non-editor either' do
        expect do
          post '/likes', params: { liked_cocktail_id: draft.id }, headers: auth_headers_for(user)
        end.not_to change(Like, :count)
        expect(response).to have_http_status(:not_found)
      end

      it 'returns 401 for an anonymous request' do
        post '/likes', params: { liked_cocktail_id: draft.id }
        expect(response).to have_http_status(:unauthorized)
      end
    end

    it 'still lets an editor like a published cocktail' do
      post '/likes', params: { liked_cocktail_id: cocktail.id }, headers: auth_headers_for(create(:user, :editor))
      expect(response).to have_http_status(:ok)
      expect(Like.last.liked_cocktail_id).to eq(cocktail.id)
    end

    it 'returns 404 for a nonexistent cocktail id' do
      post '/likes', params: { liked_cocktail_id: 0 }, headers: auth_headers_for(user)
      expect(response).to have_http_status(:not_found)
    end
  end

  describe 'GET /likes' do
    it 'excludes likes on draft cocktails for an anonymous request' do
      published = create(:cocktail, :published, creator_unknown: true)
      draft = create(:cocktail)
      create(:like, liked_cocktail: published)
      draft_like = create(:like, liked_cocktail: draft)

      get '/likes'
      ids = JSON.parse(response.body).pluck('id')
      expect(ids).not_to include(draft_like.id)
    end

    it 'includes likes on draft cocktails for an authenticated editor' do
      draft = create(:cocktail)
      draft_like = create(:like, liked_cocktail: draft)

      get '/likes', headers: auth_headers_for(create(:user, :editor))
      ids = JSON.parse(response.body).pluck('id')
      expect(ids).to include(draft_like.id)
    end

    # Direct proof that a like survives its cocktail's publish/unpublish
    # transitions — the Like row is never touched by either action, only
    # this read-time scope changes.
    it 'preserves a like across unpublish and republish, only changing visibility' do
      cocktail = create(:cocktail, :published, creator_unknown: true)
      like = create(:like, liked_cocktail: cocktail)

      cocktail.update!(published_at: nil)
      get '/likes'
      expect(JSON.parse(response.body).pluck('id')).not_to include(like.id)
      expect(Like.exists?(like.id)).to be(true)

      cocktail.update!(published_at: Time.current)
      get '/likes'
      expect(JSON.parse(response.body).pluck('id')).to include(like.id)
    end
  end

  describe 'DELETE /likes/:id' do
    let(:owner) { create(:user) }
    let(:other_user) { create(:user) }
    let(:cocktail) { create(:cocktail) }
    let(:like) { create(:like, liker: owner, liked_cocktail: cocktail) }

    context 'when unauthenticated' do
      it 'returns 401' do
        delete "/likes/#{like.id}"
        expect(response).to have_http_status(:unauthorized)
      end
    end

    context 'when authenticated as the owner' do
      it 'destroys the like' do
        delete "/likes/#{like.id}", headers: auth_headers_for(owner)
        expect(response).to have_http_status(:no_content)
      end

      # BE-1 blocks new likes on drafts but never unliking: `cocktail`
      # here is a draft.
      it 'unlikes a draft, including for an editor' do
        editor = create(:user, :editor)
        editor_like = create(:like, liker: editor, liked_cocktail: cocktail)
        delete "/likes/#{editor_like.id}", headers: auth_headers_for(editor)
        expect(response).to have_http_status(:no_content)
        expect(Like.exists?(editor_like.id)).to be(false)
      end
    end

    context 'when authenticated as a non-owner' do
      it 'returns 403' do
        delete "/likes/#{like.id}", headers: auth_headers_for(other_user)
        expect(response).to have_http_status(:forbidden)
      end
    end
  end

  # BE-1 independent review, finding 2: GET /likes/:id rendered any like,
  # including its liked_cocktail_id, with no publication check, so a
  # like id could reveal that a draft exists. No client uses it (the
  # frontend's likesSlice only POSTs /likes and DELETEs /likes/:id), so
  # the route is removed rather than gated, as GET /follows/:id was.
  describe 'GET /likes/:id (show) - removed' do
    it 'raises RoutingError for a like on a draft' do
      like = create(:like, liked_cocktail: create(:cocktail))
      expect { get "/likes/#{like.id}" }.to raise_error(ActionController::RoutingError)
    end

    it 'raises RoutingError for an editor too' do
      like = create(:like, liked_cocktail: create(:cocktail, :published, creator_unknown: true))
      expect { get "/likes/#{like.id}", headers: auth_headers_for(create(:user, :editor)) }
        .to raise_error(ActionController::RoutingError)
    end
  end

  describe 'PATCH /likes/:id - never an action' do
    it 'raises RoutingError' do
      like = create(:like)
      expect { patch "/likes/#{like.id}", headers: auth_headers_for(like.liker) }
        .to raise_error(ActionController::RoutingError)
    end
  end
end
