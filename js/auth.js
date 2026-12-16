/* ==============================================================================
   Kitchenware Rentals Ltd — Authentication & Role Resolution
   ==============================================================================
   Roles are resolved from the authenticated Supabase session plus the profiles
   table only. Demo-role switching (?demo=..., or a kwr_demo_user localStorage
   override) has been removed: it let anyone obtain the super-admin UI without
   credentials.

   These client-side checks are a UX convenience, not a security boundary. Real
   authorization MUST be enforced by Row-Level Security and server-side
   functions in Postgres.
   ============================================================================== */

async function checkAuth(requiredRole = null) {
  // Purge any demo session left behind by an older build of the app, so a
  // stale browser cannot keep impersonating a privileged role.
  try {
    localStorage.removeItem('kwr_demo_user');
  } catch (e) {
    /* storage unavailable — nothing to clean up */
  }

  const { data: { session }, error } = await db.auth.getSession();

  if (error) console.error('Session lookup failed:', error);

  if (!session) {
    if (window.location.pathname.indexOf('login.html') === -1) {
      // Preserve deep links (e.g. a scanned ?invoice=INV-0001 QR code) across
      // the login round-trip.
      const here = window.location.pathname.split('/').pop() || 'index.html';
      const target = `${here}${window.location.search}`;
      window.location.href = `login.html?redirect=${encodeURIComponent(target)}`;
    }
    return null;
  }

  // Fetch profile to get the authoritative role.
  const { data: profile, error: profileError } = await db
    .from('profiles')
    .select('role')
    .eq('id', session.user.id)
    .single();

  if (profileError || !profile) {
    console.error('Error fetching profile:', profileError);
    return null;
  }

  const userRole = profile.role;

  if (requiredRole && !canAccessTab(userRole, requiredRole)) {
    alert('Unauthorized access to this section');
    window.location.href = 'index.html';
    return null;
  }

  return { session, user: session.user, role: userRole };
}

function canAccessTab(role, tabName) {
  if (!role) return false;
  if (role === 'super_admin' || role === 'admin') return true;
  if (role === 'data_entry' && tabName === 'data_entry') return true;
  // Return alerts are operational: whoever handles hire and returns needs to
  // see the queue and send reminders. Settings inside the panel stay Super
  // Admin only, checked separately in alerts.js.
  if (role === 'invoicing' && (tabName === 'invoicing' || tabName === 'return_alerts')) return true;
  if (role === 'data_entry' && tabName === 'return_alerts') return true;
  if (role === 'analyst' && tabName === 'analysis') return true;
  return false;
}

async function login(email, password) {
  const { data, error } = await db.auth.signInWithPassword({
    email,
    password
  });
  return { data, error };
}

async function logout() {
  // Clear demo leftovers from older builds as well as the real session.
  try {
    localStorage.removeItem('kwr_demo_user');
  } catch (e) {
    /* ignore */
  }
  await db.auth.signOut();
  window.location.href = 'login.html';
}

window.auth = {
  checkAuth,
  canAccessTab,
  login,
  logout
};
