# MatchRoom Web

Deploy this folder as a static site. It shares the same Supabase Auth project and room backend as the Android app.

Before publishing, configure Supabase Authentication:
- Enable Email and Google providers.
- Add this deployed site URL to Authentication → URL Configuration → Redirect URLs.
- Configure the Google OAuth Client ID/Secret in Supabase (never put the client secret in these files).

The web OAuth callback returns to the current page URL. Keep `index.html`, `app.js`, `auth.js`, and `style.css` in the same directory.
