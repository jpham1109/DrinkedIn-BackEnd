require 'rails_helper'

# BE-1 independent review, finding 3: every response that can carry
# unpublished (draft) data to an editor is marked
# `Cache-Control: private, no-store`, through the shared
# EditorCacheControl concern. Responses to non-editors, which never
# contain drafts, keep Rails' default caching headers, and every
# endpoint keeps its existing authorization.
RSpec.describe 'Editor Cache-Control', type: :request do
  let(:editor) { create(:user, :editor) }
  let(:member) { create(:user) }
  let!(:draft) { create(:cocktail, submitted_by: editor) }

  def no_store?
    response.headers['Cache-Control'] == 'private, no-store'
  end

  describe 'editorial cocktail writes (editor-only)' do
    it 'marks create, update, publish, unpublish and delete responses no-store' do
      category = create(:category)
      post '/cocktails', params: { cocktail: { name: 'New', category_id: category.id, ingredients: 'gin' } },
                         headers: auth_headers_for(editor)
      expect(response).to have_http_status(:created)
      expect(no_store?).to be(true)

      patch "/cocktails/#{draft.id}", params: { cocktail: { name: 'Edited' } }, headers: auth_headers_for(editor)
      expect(response).to have_http_status(:ok)
      expect(no_store?).to be(true)

      draft.update!(creator_unknown: true)
      post "/cocktails/#{draft.id}/publish", headers: auth_headers_for(editor)
      expect(response).to have_http_status(:ok)
      expect(no_store?).to be(true)

      delete "/cocktails/#{draft.id}", headers: auth_headers_for(editor)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(no_store?).to be(true)

      post "/cocktails/#{draft.id}/unpublish", headers: auth_headers_for(editor)
      expect(response).to have_http_status(:ok)
      expect(no_store?).to be(true)

      delete "/cocktails/#{draft.id}", headers: auth_headers_for(editor)
      expect(response).to have_http_status(:no_content)
      expect(no_store?).to be(true)
    end

    it 'still refuses a non-editor with 403' do
      patch "/cocktails/#{draft.id}", params: { cocktail: { name: 'Nope' } }, headers: auth_headers_for(member)
      expect(response).to have_http_status(:forbidden)
      expect(draft.reload.name).not_to eq('Nope')
    end
  end

  describe 'PATCH /me' do
    it 'is no-store for an editor, whose account includes draft data' do
      patch '/me', params: { user: { location: 'Hanoi' } }, headers: auth_headers_for(editor)
      expect(response).to have_http_status(:ok)
      expect(no_store?).to be(true)
    end

    it 'keeps default caching headers for a non-editor' do
      patch '/me', params: { user: { location: 'Hanoi' } }, headers: auth_headers_for(member)
      expect(response).to have_http_status(:ok)
      expect(no_store?).to be(false)
    end
  end

  describe 'user lookups' do
    it 'marks GET /users/:id no-store for an editor' do
      get "/users/#{member.id}", headers: auth_headers_for(editor)
      expect(response).to have_http_status(:ok)
      expect(no_store?).to be(true)
    end

    it 'keeps default caching headers for a non-editor viewing their own profile' do
      get "/users/#{member.id}", headers: auth_headers_for(member)
      expect(response).to have_http_status(:ok)
      expect(no_store?).to be(false)
    end

    it "still conceals another user's profile from a non-editor with 404" do
      get "/users/#{editor.id}", headers: auth_headers_for(member)
      expect(response).to have_http_status(:not_found)
    end

    it 'marks GET /users no-store for an editor and still refuses a non-editor' do
      get '/users', headers: auth_headers_for(editor)
      expect(response).to have_http_status(:ok)
      expect(no_store?).to be(true)

      get '/users', headers: auth_headers_for(member)
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe 'categories' do
    it 'marks GET /categories and GET /categories/:id no-store for an editor' do
      get '/categories', headers: auth_headers_for(editor)
      expect(no_store?).to be(true)
      get "/categories/#{draft.category_id}", headers: auth_headers_for(editor)
      expect(response).to have_http_status(:ok)
      expect(no_store?).to be(true)
    end

    it 'keeps default caching headers for an anonymous request' do
      get '/categories'
      expect(no_store?).to be(false)
      get "/categories/#{draft.category_id}"
      expect(no_store?).to be(false)
    end
  end

  describe 'GET /likes' do
    before { create(:like, liked_cocktail: draft) }

    it 'is no-store for an editor, who sees likes on drafts' do
      get '/likes', headers: auth_headers_for(editor)
      expect(response.parsed_body.size).to eq(1)
      expect(no_store?).to be(true)
    end

    it 'keeps default caching headers and hides draft likes for an anonymous request' do
      get '/likes'
      expect(response.parsed_body).to be_empty
      expect(no_store?).to be(false)
    end
  end

  describe 'GET /favorites' do
    it "is no-store for an editor, whose nested user includes the editor's drafts" do
      get '/favorites', headers: auth_headers_for(editor)
      expect(response).to have_http_status(:ok)
      expect(no_store?).to be(true)
    end

    it 'keeps default caching headers for a non-editor' do
      get '/favorites', headers: auth_headers_for(member)
      expect(no_store?).to be(false)
    end
  end
end
