/* ==============================================================================
   Kitchenware Rentals Ltd — Login Page Logic
   ============================================================================== */

const form = document.getElementById('loginForm');
const loading = document.getElementById('loading');
const errorMsg = document.getElementById('error-msg');

// Only allow internal app pages as post-login destinations.
function postLoginUrl() {
  const raw = new URLSearchParams(window.location.search).get('redirect') || '';
  if (/^index\.html(\?|$)/.test(raw)) return raw;
  return 'index.html';
}

form.onsubmit = async (e) => {
  e.preventDefault();
  loading.style.display = 'flex';
  errorMsg.style.display = 'none';

  const email = document.getElementById('email').value;
  const password = document.getElementById('password').value;

  try {
    const { data, error } = await auth.login(email, password);

    if (error) {
      errorMsg.textContent = error.message;
      errorMsg.style.display = 'block';
    } else {
      // Success! auth.js handles the session check and redirect
      window.location.href = postLoginUrl();
    }
  } catch (err) {
    errorMsg.textContent = 'An unexpected error occurred.';
    errorMsg.style.display = 'block';
  } finally {
    loading.style.display = 'none';
  }
};

// Demo mode is gone. Remove any override stored by an older build, then send
// users who already have a real Supabase session straight to the app.
(async () => {
  try {
    localStorage.removeItem('kwr_demo_user');
  } catch (e) {
    /* ignore */
  }
  const { data: { session } } = await db.auth.getSession();
  if (session) {
    window.location.href = postLoginUrl();
  }
})();
