import { useEffect, useState, type ReactNode } from 'react';
import { AuthProvider, useAuth } from './context/AuthContext';
import AuthPage from './pages/AuthPage';
import Layout, { AdminSubPage, Page } from './components/Layout';
import Dashboard from './pages/Dashboard';
import SessionsPage from './pages/SessionsPage';
import CourtsPage from './pages/CourtsPage';
import LeaderboardPage from './pages/LeaderboardPage';
import AdminPage from './pages/AdminPage';
import HistoryPage from './pages/HistoryPage';
import MatchManager from './pages/MatchManager';
import HelpPage from './pages/HelpPage';
import ResetPasswordPage from './pages/ResetPasswordPage';
import RotationPlannerPage from './pages/RotationPlannerPage';
import GroupChallengesPage from './pages/GroupChallengesPage';
import ProfilePage from './pages/ProfilePage';
import { Environment, supabase, type Session } from './lib/supabase';
import { Feather } from 'lucide-react';

function AppContent() {
  const { user, loading, appName, isAdmin, passwordRecovery } = useAuth();
  const [currentPage, setCurrentPage] = useState<Page>('dashboard');
  const [adminSubPage, setAdminSubPage] = useState<AdminSubPage>('sessions');
  const [playerEnvFilter, setPlayerEnvFilter] = useState<Environment>('prod');
  const pageEnvFilter: Environment = isAdmin ? playerEnvFilter : 'prod';
  const landingKey = user?.id || '';
  const [landingReadyKey, setLandingReadyKey] = useState('');

  useEffect(() => {
    if (!user || passwordRecovery) { setLandingReadyKey(''); return; }
    if (landingReadyKey === landingKey) return;
    let cancelled = false;
    const userId = user.id;
    async function chooseLandingPage() {
      let landingPage: Page = 'dashboard';
      const now = new Date();
      const today = `${now.getFullYear()}-${String(now.getMonth() + 1).padStart(2, '0')}-${String(now.getDate()).padStart(2, '0')}`;
      const { data, error } = await supabase.from('sessions')
        .select('id, session_type, session_date, start_time, end_time')
        .eq('environment', pageEnvFilter).eq('status', 'in_progress').eq('session_date', today)
        .order('session_date', { ascending: false })
        .order('start_time', { ascending: false });
      if (!error && data?.length) {
        let sessions = data as Pick<Session, 'id' | 'session_type' | 'session_date' | 'start_time' | 'end_time'>[];
        if (!isAdmin) {
          const [availability, rosters] = await Promise.all([
            supabase.from('session_availability').select('session_id').eq('player_id', userId).eq('available', true),
            supabase.from('competition_rosters').select('competition:competitions!inner(session_id)').eq('player_id', userId),
          ]);
          const availableIds = new Set((availability.data || []).map((row) => row.session_id));
          const rosterIds = new Set(((rosters.data || []) as unknown as Array<{ competition: { session_id: string } | { session_id: string }[] | null }>).flatMap((row) => {
            const competition = Array.isArray(row.competition) ? row.competition[0] : row.competition;
            return competition?.session_id ? [competition.session_id] : [];
          }));
          const now = Date.now();
          sessions = sessions.filter((session) => session.session_type === 'group_challenge'
            ? rosterIds.has(session.id)
            : availableIds.has(session.id) && now >= new Date(`${session.session_date}T${session.start_time}`).getTime()
              && now <= new Date(`${session.session_date}T${session.end_time}`).getTime());
        }
        if (sessions[0]) landingPage = sessions[0].session_type === 'group_challenge' ? 'challenges' : 'matches';
      }
      if (!cancelled) { setCurrentPage(landingPage); setLandingReadyKey(landingKey); }
    }
    chooseLandingPage().catch(() => {
      if (!cancelled) { setCurrentPage('dashboard'); setLandingReadyKey(landingKey); }
    });
    return () => { cancelled = true; };
  }, [user?.id, pageEnvFilter, isAdmin, passwordRecovery, landingKey, landingReadyKey]);

  if (loading || (user && !passwordRecovery && landingReadyKey !== landingKey)) {
    return (
      <div className="min-h-screen bg-slate-950 flex items-center justify-center">
        <div className="flex flex-col items-center gap-4">
          <div className="w-12 h-12 bg-emerald-500 rounded-2xl flex items-center justify-center animate-pulse">
            <Feather className="w-6 h-6 text-white" />
          </div>
          <p className="text-slate-400 text-sm">Loading {appName}...</p>
        </div>
      </div>
    );
  }

  if (!user) return <AuthPage />;
  if (passwordRecovery) return <ResetPasswordPage />;

  function renderPage(page: Page): ReactNode {
    const pages: Record<Page, ReactNode> = {
      dashboard: <Dashboard envFilter={pageEnvFilter} />,
      sessions: <SessionsPage envFilter={pageEnvFilter} />,
      courts: <CourtsPage envFilter={pageEnvFilter} />,
      matches: <MatchManager envFilter={pageEnvFilter} />,
      planner: <RotationPlannerPage envFilter={pageEnvFilter} />,
      challenges: <GroupChallengesPage envFilter={pageEnvFilter} />,
      leaderboard: <LeaderboardPage envFilter={pageEnvFilter} />,
      history: <HistoryPage envFilter={pageEnvFilter} />,
      help: <HelpPage />,
      profile: <ProfilePage />,
      admin: <AdminPage tab={adminSubPage} />,
    };

    return pages[page];
  }

  return (
    <Layout
      currentPage={currentPage}
      onNavigate={setCurrentPage}
      adminSubPage={adminSubPage}
      onAdminSubPageChange={setAdminSubPage}
      playerEnvFilter={playerEnvFilter}
      onPlayerEnvFilterChange={setPlayerEnvFilter}
    >
      {renderPage(currentPage)}
    </Layout>
  );
}

export default function App() {
  return (
    <AuthProvider>
      <AppContent />
    </AuthProvider>
  );
}


