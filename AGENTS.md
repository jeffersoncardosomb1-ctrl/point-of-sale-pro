# Database integration

- Keep inventory saving and conference RPCs callable by authenticated users with server-side active-user checks; the app requires these SECURITY DEFINER entry points while internal inventory helpers must not be callable through the public API.
- Apply missing schema migrations instead of manually editing generated Supabase types; the preview types must match the connected database.