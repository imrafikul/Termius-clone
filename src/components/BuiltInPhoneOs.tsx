import React, { useEffect, useMemo, useState } from 'react';
import {
  Youtube,
  Globe,
  Shield,
  Activity,
  ShoppingBag,
  Server,
  ChevronLeft,
  Circle,
  Square,
  Play,
  RefreshCw,
  ExternalLink,
  Wifi,
  Power,
  Terminal,
  Cpu,
  AlertCircle,
  CheckCircle2,
  ArrowRight,
  Search,
} from 'lucide-react';
import {
  ConnectionState,
  ConnectionStats,
  PingProbeResult,
  PortCheckResult,
  VpnProfile,
  VpnProtocol,
} from '../types/vpn';
import {
  checkRouterPorts,
  fetchRealClientIp,
  runPingProbe,
} from '../services/api';

export type PhoneAppId = 'home' | 'youtube' | 'vpn' | 'browser' | 'nettools' | 'playstore';

interface BuiltInPhoneOsProps {
  profiles: VpnProfile[];
  activeProfile: VpnProfile | null;
  connectionState: ConnectionState;
  connectionStats: ConnectionStats;
  onConnectProfile?: (profile: VpnProfile, overrideProtocol?: VpnProtocol) => void;
  onDisconnectVpn?: () => void;
  onSwitchToCloudStream: () => void;
  onOpenSetupScript: () => void;
  onNavigateTab?: (tab: 'webui' | 'huawei-olt' | 'terminal' | 'profiles') => void;
  externalResetSignal?: number;
}

const QUICK_VIDEOS = [
  { id: 'dQw4w9WgXcQ', title: 'Test HD Stream (1080p)', channel: 'Audio / Video Check' },
  { id: 'jfKfPfyJRdk', title: 'Lofi Radio Live Stream', channel: '24/7 Live Bandwidth Test' },
  { id: 'LXb3EKWsInQ', title: '4K Nature HDR Sample', channel: '4K Throughput Test' },
];

const QUICK_BOOKMARKS = [
  { label: 'Wikipedia', url: 'https://en.m.wikipedia.org' },
  { label: 'Example.com', url: 'https://example.com' },
  { label: 'Archive.org', url: 'https://archive.org' },
];

function extractYouTubeVideoId(input: string): string | null {
  const trimmed = input.trim();
  if (/^[a-zA-Z0-9_-]{11}$/.test(trimmed)) {
    return trimmed;
  }
  try {
    const parsed = new URL(trimmed);
    const host = parsed.hostname.replace(/^www\./, '').toLowerCase();
    if (host === 'youtu.be') {
      const id = parsed.pathname.split('/').filter(Boolean)[0] || '';
      return /^[a-zA-Z0-9_-]{11}$/.test(id) ? id : null;
    }
    if (host === 'youtube.com' || host === 'm.youtube.com' || host === 'music.youtube.com') {
      const vParam = parsed.searchParams.get('v');
      if (vParam && /^[a-zA-Z0-9_-]{11}$/.test(vParam)) return vParam;
      const parts = parsed.pathname.split('/').filter(Boolean);
      if ((parts[0] === 'shorts' || parts[0] === 'embed' || parts[0] === 'live') && parts[1]) {
        return /^[a-zA-Z0-9_-]{11}$/.test(parts[1]) ? parts[1] : null;
      }
    }
  } catch {
    return null;
  }
  return null;
}

function normalizeSafeWebUrl(input: string): string | null {
  const raw = input.trim();
  if (!raw) return null;
  const candidate = /^https?:\/\//i.test(raw) ? raw : `https://${raw}`;
  try {
    const parsed = new URL(candidate);
    if (parsed.protocol === 'https:' || parsed.protocol === 'http:') {
      return parsed.toString();
    }
  } catch {
    return null;
  }
  return null;
}

export const BuiltInPhoneOs: React.FC<BuiltInPhoneOsProps> = ({
  profiles,
  activeProfile,
  connectionState,
  connectionStats,
  onConnectProfile,
  onDisconnectVpn,
  onSwitchToCloudStream,
  onOpenSetupScript,
  onNavigateTab,
  externalResetSignal = 0,
}) => {
  const [activeApp, setActiveApp] = useState<PhoneAppId>('home');
  const [recentApps, setRecentApps] = useState<PhoneAppId[]>(['youtube', 'vpn', 'browser', 'nettools']);
  const [showRecents, setShowRecents] = useState(false);
  const [clockText, setClockText] = useState(() =>
    new Date().toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' })
  );

  // Real detected IP state
  const [publicIp, setPublicIp] = useState<string>('');
  const [ipLoading, setIpLoading] = useState(false);

  // YouTube App state
  const [ytInput, setYtInput] = useState('');
  const [ytVideoId, setYtVideoId] = useState<string>('jfKfPfyJRdk');
  const [ytError, setYtError] = useState<string | null>(null);
  const [ytKey, setYtKey] = useState(0);

  // VPN App state
  const [selectedVpnId, setSelectedVpnId] = useState<string>(activeProfile?.id || '');
  const [selectedProtocol, setSelectedProtocol] = useState<VpnProtocol>(
    activeProfile?.protocol || 'l2tp'
  );

  // Mobile Browser state
  const [browserInput, setBrowserInput] = useState('https://en.m.wikipedia.org');
  const [browserUrl, setBrowserUrl] = useState('https://en.m.wikipedia.org');
  const [browserError, setBrowserError] = useState<string | null>(null);
  const [browserKey, setBrowserKey] = useState(0);

  // Net Tools state (Real Ping & Port Check)
  const [diagHost, setDiagHost] = useState(activeProfile?.server || '8.8.8.8');
  const [diagBusy, setDiagBusy] = useState(false);
  const [pingResult, setPingResult] = useState<PingProbeResult | null>(null);
  const [portResults, setPortResults] = useState<PortCheckResult[] | null>(null);
  const [diagError, setDiagError] = useState<string | null>(null);

  useEffect(() => {
    const timer = setInterval(() => {
      setClockText(new Date().toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' }));
    }, 15000);
    return () => clearInterval(timer);
  }, []);

  useEffect(() => {
    if (externalResetSignal > 0) {
      setYtKey((k) => k + 1);
      setBrowserKey((k) => k + 1);
    }
  }, [externalResetSignal]);

  const refreshRealIp = async () => {
    setIpLoading(true);
    try {
      const res = await fetchRealClientIp();
      setPublicIp(res.ip || 'Unavailable');
    } catch {
      setPublicIp('Unavailable');
    } finally {
      setIpLoading(false);
    }
  };

  useEffect(() => {
    void refreshRealIp();
  }, [connectionState]);

  const chosenVpnProfile = useMemo(() => {
    return profiles.find((p) => p.id === selectedVpnId) || activeProfile || profiles[0] || null;
  }, [profiles, selectedVpnId, activeProfile]);

  const isVpnConnected = connectionState === 'CONNECTED';
  const isVpnConnecting =
    connectionState === 'CONNECTING_TCP' ||
    connectionState === 'PPTP_HANDSHAKE' ||
    connectionState === 'AUTHENTICATING';

  const openApp = (app: PhoneAppId) => {
    setShowRecents(false);
    setActiveApp(app);
    if (app !== 'home') {
      setRecentApps((prev) => [app, ...prev.filter((a) => a !== app)].slice(0, 4));
    }
  };

  const handleYouTubeSubmit = (e: React.FormEvent) => {
    e.preventDefault();
    setYtError(null);
    const id = extractYouTubeVideoId(ytInput);
    if (!id) {
      setYtError('সঠিক YouTube ভিডিও লিংক বা ১১-অক্ষরের Video ID দিন।');
      return;
    }
    setYtVideoId(id);
    setYtKey((k) => k + 1);
  };

  const handleBrowserSubmit = (e: React.FormEvent) => {
    e.preventDefault();
    setBrowserError(null);
    const safe = normalizeSafeWebUrl(browserInput);
    if (!safe) {
      setBrowserError('সঠিক ওয়েবসাইট URL দিন (যেমন https://example.com)');
      return;
    }
    setBrowserInput(safe);
    setBrowserUrl(safe);
    setBrowserKey((k) => k + 1);
  };

  const handleRunPing = async () => {
    const target = diagHost.trim();
    if (!target) return;
    setDiagBusy(true);
    setDiagError(null);
    setPortResults(null);
    try {
      const res = await runPingProbe(target, 80, 4, 'auto');
      setPingResult(res);
    } catch (err: unknown) {
      setDiagError(err instanceof Error ? err.message : 'Ping failed');
    } finally {
      setDiagBusy(false);
    }
  };

  const handleRunPortScan = async () => {
    const target = diagHost.trim();
    if (!target) return;
    setDiagBusy(true);
    setDiagError(null);
    setPingResult(null);
    try {
      const res = await checkRouterPorts(target, [22, 23, 80, 443, 1723, 8291]);
      setPortResults(res);
    } catch (err: unknown) {
      setDiagError(err instanceof Error ? err.message : 'Port scan failed');
    } finally {
      setDiagBusy(false);
    }
  };

  const appMeta: Record<Exclude<PhoneAppId, 'home'>, { name: string; color: string; icon: React.ComponentType<{ className?: string }> }> = {
    youtube: { name: 'YouTube', color: 'bg-red-600 text-white', icon: Youtube },
    vpn: { name: 'MikroTik VPN', color: 'bg-emerald-600 text-white', icon: Shield },
    browser: { name: 'Chrome Web', color: 'bg-blue-600 text-white', icon: Globe },
    nettools: { name: 'Net Tools', color: 'bg-slate-800 text-white', icon: Activity },
    playstore: { name: 'Play Store', color: 'bg-teal-600 text-white', icon: ShoppingBag },
  };

  return (
    <div className="w-full h-full flex flex-col bg-slate-950 text-slate-100 select-none overflow-hidden">
      {/* Android Inner Status Bar */}
      <div className="h-7 px-3.5 bg-slate-950 border-b border-slate-800/80 flex items-center justify-between text-[11px] font-mono text-slate-300 shrink-0 tabular-nums">
        <span>{clockText}</span>
        <div className="flex items-center gap-2">
          <span className={isVpnConnected ? 'text-emerald-400 font-semibold' : 'text-slate-400'}>
            {isVpnConnected
              ? `VPN ${(connectionStats.activeProtocol || 'TUN').toUpperCase()}`
              : 'Instant Mode'}
          </span>
          <Wifi className="w-3.5 h-3.5 text-slate-300" />
        </div>
      </div>

      {/* Main Screen Area */}
      <div className="flex-1 overflow-y-auto bg-slate-950 relative">
        {showRecents ? (
          <div className="p-4 space-y-3">
            <div className="flex items-center justify-between">
              <h3 className="text-xs font-semibold text-slate-200">Recent Apps</h3>
              <button
                type="button"
                onClick={() => setShowRecents(false)}
                className="text-xs text-slate-400 hover:text-white px-2 py-1 cursor-pointer"
              >
                Close
              </button>
            </div>
            <div className="grid grid-cols-2 gap-2.5">
              {recentApps.map((appId) => {
                if (appId === 'home') return null;
                const meta = appMeta[appId];
                const Icon = meta.icon;
                return (
                  <button
                    key={appId}
                    type="button"
                    onClick={() => openApp(appId)}
                    className="p-3 rounded-xl bg-slate-900 border border-slate-800 hover:border-slate-600 text-left space-y-2 cursor-pointer"
                  >
                    <div className={`w-8 h-8 rounded-lg flex items-center justify-center ${meta.color}`}>
                      <Icon className="w-4 h-4" />
                    </div>
                    <div className="text-xs font-semibold text-white">{meta.name}</div>
                  </button>
                );
              })}
            </div>
          </div>
        ) : activeApp === 'home' ? (
          /* Android Launcher Home Screen */
          <div className="p-4 flex flex-col justify-between min-h-full gap-4 bg-gradient-to-b from-slate-900 via-slate-950 to-slate-950">
            <div className="space-y-4">
              {/* Top Clock & Real VPN / IP Widget */}
              <div className="rounded-2xl bg-slate-900/95 border border-slate-800 p-3.5 space-y-2.5">
                <div className="flex items-center justify-between gap-2">
                  <div>
                    <div className="text-lg font-bold font-mono text-white tabular-nums leading-none">
                      {clockText}
                    </div>
                    <div className="text-[11px] text-slate-400 mt-1 font-mono tabular-nums">
                      {isVpnConnected
                        ? `Tunnel IP: ${connectionStats.assignedTunnelIp}`
                        : `IP: ${ipLoading ? 'Checking...' : publicIp || 'Ready'}`}
                    </div>
                  </div>
                  <button
                    type="button"
                    onClick={() => openApp('vpn')}
                    className={`min-h-[36px] px-3 py-1.5 rounded-lg text-[11px] font-semibold cursor-pointer whitespace-nowrap ${
                      isVpnConnected
                        ? 'bg-emerald-600 text-white'
                        : 'bg-slate-800 hover:bg-slate-700 text-slate-100 border border-slate-700'
                    }`}
                  >
                    {isVpnConnected ? 'VPN Active' : 'Open VPN'}
                  </button>
                </div>

                <div className="text-[11px] text-slate-400 border-t border-slate-800 pt-2 flex items-center justify-between">
                  <span className="truncate">
                    {chosenVpnProfile
                      ? `${chosenVpnProfile.name} · ${chosenVpnProfile.server}`
                      : 'No VPN profile selected'}
                  </span>
                  <button
                    type="button"
                    onClick={() => void refreshRealIp()}
                    title="Refresh Real IP"
                    className="text-slate-300 hover:text-white p-1 cursor-pointer shrink-0"
                  >
                    <RefreshCw className={`w-3.5 h-3.5 ${ipLoading ? 'animate-spin' : ''}`} />
                  </button>
                </div>
              </div>

              {/* Search / Quick YouTube or URL Bar */}
              <form
                onSubmit={(e) => {
                  e.preventDefault();
                  const ytId = extractYouTubeVideoId(browserInput);
                  if (ytId) {
                    setYtVideoId(ytId);
                    openApp('youtube');
                  } else {
                    const safe = normalizeSafeWebUrl(browserInput);
                    if (safe) {
                      setBrowserUrl(safe);
                      openApp('browser');
                    }
                  }
                }}
                className="flex items-center gap-2 bg-slate-900 border border-slate-800 rounded-xl px-3 py-2"
              >
                <Search className="w-3.5 h-3.5 text-slate-400 shrink-0" />
                <input
                  type="text"
                  value={browserInput}
                  onChange={(e) => setBrowserInput(e.target.value)}
                  placeholder="Paste YouTube link or URL..."
                  className="bg-transparent text-xs text-slate-100 placeholder:text-slate-500 flex-1 min-w-0 focus:outline-none"
                />
                <button
                  type="submit"
                  className="text-xs text-slate-300 hover:text-white px-1.5 cursor-pointer"
                  aria-label="Go"
                >
                  <ArrowRight className="w-3.5 h-3.5" />
                </button>
              </form>

              {/* Main Android App Icons Grid */}
              <div className="grid grid-cols-3 gap-3 pt-1">
                {(
                  [
                    { id: 'youtube' as const, label: 'YouTube', color: 'bg-red-600', icon: Youtube },
                    { id: 'browser' as const, label: 'Chrome', color: 'bg-blue-600', icon: Globe },
                    { id: 'vpn' as const, label: 'PPTP / VPN', color: 'bg-emerald-600', icon: Shield },
                    { id: 'nettools' as const, label: 'Ping / Port', color: 'bg-slate-700', icon: Activity },
                    { id: 'playstore' as const, label: 'Play Store', color: 'bg-teal-600', icon: ShoppingBag },
                  ] as const
                ).map((item) => {
                  const Icon = item.icon;
                  return (
                    <button
                      key={item.id}
                      type="button"
                      onClick={() => openApp(item.id)}
                      className="flex flex-col items-center gap-1.5 p-2 rounded-xl hover:bg-slate-900 active:scale-95 transition-transform cursor-pointer min-h-[72px]"
                    >
                      <div
                        className={`w-12 h-12 rounded-2xl ${item.color} text-white flex items-center justify-center shadow-md`}
                      >
                        <Icon className="w-6 h-6" />
                      </div>
                      <span className="text-[11px] font-medium text-slate-200 truncate max-w-full">
                        {item.label}
                      </span>
                    </button>
                  );
                })}

                {onNavigateTab && (
                  <button
                    type="button"
                    onClick={() => onNavigateTab('huawei-olt')}
                    className="flex flex-col items-center gap-1.5 p-2 rounded-xl hover:bg-slate-900 active:scale-95 transition-transform cursor-pointer min-h-[72px]"
                  >
                    <div className="w-12 h-12 rounded-2xl bg-indigo-600 text-white flex items-center justify-center shadow-md">
                      <Server className="w-6 h-6" />
                    </div>
                    <span className="text-[11px] font-medium text-slate-200 truncate max-w-full">
                      OLT WebUI
                    </span>
                  </button>
                )}
              </div>
            </div>

            {/* Bottom Dock inside Home Screen */}
            <div className="rounded-2xl bg-slate-900/90 border border-slate-800 px-3 py-2 flex items-center justify-around">
              <button
                type="button"
                onClick={() => openApp('vpn')}
                title="VPN Manager"
                className="w-11 h-11 rounded-xl bg-emerald-600/20 text-emerald-400 hover:bg-emerald-600 hover:text-white flex items-center justify-center transition-colors cursor-pointer"
              >
                <Shield className="w-5 h-5" />
              </button>
              <button
                type="button"
                onClick={() => openApp('browser')}
                title="Chrome Browser"
                className="w-11 h-11 rounded-xl bg-blue-600/20 text-blue-400 hover:bg-blue-600 hover:text-white flex items-center justify-center transition-colors cursor-pointer"
              >
                <Globe className="w-5 h-5" />
              </button>
              <button
                type="button"
                onClick={() => openApp('youtube')}
                title="YouTube Player"
                className="w-11 h-11 rounded-xl bg-red-600/20 text-red-400 hover:bg-red-600 hover:text-white flex items-center justify-center transition-colors cursor-pointer"
              >
                <Youtube className="w-5 h-5" />
              </button>
              {onNavigateTab ? (
                <button
                  type="button"
                  onClick={() => onNavigateTab('terminal')}
                  title="Live Telnet / SSH"
                  className="w-11 h-11 rounded-xl bg-slate-800 text-slate-200 hover:bg-slate-700 flex items-center justify-center transition-colors cursor-pointer"
                >
                  <Terminal className="w-5 h-5" />
                </button>
              ) : (
                <button
                  type="button"
                  onClick={() => openApp('nettools')}
                  title="Network Tools"
                  className="w-11 h-11 rounded-xl bg-slate-800 text-slate-200 hover:bg-slate-700 flex items-center justify-center transition-colors cursor-pointer"
                >
                  <Activity className="w-5 h-5" />
                </button>
              )}
            </div>
          </div>
        ) : activeApp === 'youtube' ? (
          /* Real YouTube Video Player App */
          <div className="flex flex-col h-full bg-neutral-950">
            <div className="px-3 py-2.5 bg-neutral-900 border-b border-neutral-800 flex items-center justify-between gap-2">
              <div className="flex items-center gap-2">
                <Youtube className="w-4 h-4 text-red-500" />
                <span className="text-xs font-bold text-white">YouTube Player</span>
              </div>
              <a
                href={`https://www.youtube.com/watch?v=${ytVideoId}`}
                target="_blank"
                rel="noopener noreferrer"
                className="text-[11px] text-neutral-400 hover:text-white flex items-center gap-1"
              >
                <span>Open</span>
                <ExternalLink className="w-3 h-3" />
              </a>
            </div>

            {/* Real Embedded YouTube Player */}
            <div className="w-full aspect-video bg-black shrink-0">
              <iframe
                key={`${ytVideoId}_${ytKey}`}
                src={`https://www.youtube-nocookie.com/embed/${ytVideoId}?rel=0&modestbranding=1`}
                title="YouTube Video Player"
                allow="accelerometer; autoplay; clipboard-write; encrypted-media; gyroscope; picture-in-picture; fullscreen"
                allowFullScreen
                className="w-full h-full border-0"
              />
            </div>

            <div className="p-3 space-y-3 flex-1 overflow-y-auto">
              <form onSubmit={handleYouTubeSubmit} className="flex items-center gap-1.5">
                <input
                  type="text"
                  value={ytInput}
                  onChange={(e) => setYtInput(e.target.value)}
                  placeholder="YouTube URL বা Video ID পেস্ট করুন..."
                  className="flex-1 min-w-0 bg-neutral-900 border border-neutral-700 rounded-lg px-2.5 py-2 text-xs text-white placeholder:text-neutral-500 focus:outline-none focus:border-red-500"
                />
                <button
                  type="submit"
                  className="px-3 py-2 rounded-lg bg-red-600 hover:bg-red-500 text-white text-xs font-semibold flex items-center gap-1 cursor-pointer shrink-0"
                >
                  <Play className="w-3 h-3 fill-current" />
                  <span>Play</span>
                </button>
              </form>

              {ytError && (
                <div className="text-[11px] text-red-300 bg-red-950/60 border border-red-800 rounded-lg px-2.5 py-1.5">
                  {ytError}
                </div>
              )}

              <div className="space-y-1.5">
                <div className="text-[11px] font-semibold text-neutral-400">Quick Test Streams</div>
                {QUICK_VIDEOS.map((vid) => (
                  <button
                    key={vid.id}
                    type="button"
                    onClick={() => {
                      setYtVideoId(vid.id);
                      setYtError(null);
                      setYtKey((k) => k + 1);
                    }}
                    className={`w-full text-left px-3 py-2.5 rounded-xl border transition-colors flex items-center justify-between gap-2 cursor-pointer ${
                      ytVideoId === vid.id
                        ? 'bg-neutral-800 border-red-600 text-white'
                        : 'bg-neutral-900 border-neutral-800 text-neutral-300 hover:bg-neutral-800'
                    }`}
                  >
                    <div className="min-w-0">
                      <div className="text-xs font-semibold truncate">{vid.title}</div>
                      <div className="text-[10px] text-neutral-400 truncate">{vid.channel}</div>
                    </div>
                    <Play className="w-3.5 h-3.5 text-red-500 shrink-0" />
                  </button>
                ))}
              </div>
            </div>
          </div>
        ) : activeApp === 'vpn' ? (
          /* Real MikroTik VPN & IP Checker App */
          <div className="p-3.5 space-y-3.5">
            <div className="flex items-center justify-between">
              <div className="flex items-center gap-2">
                <Shield className="w-4 h-4 text-emerald-400" />
                <span className="text-xs font-bold text-white">MikroTik VPN Client</span>
              </div>
              <button
                type="button"
                onClick={() => void refreshRealIp()}
                className="text-[11px] text-slate-300 hover:text-white flex items-center gap-1 cursor-pointer"
              >
                <RefreshCw className={`w-3 h-3 ${ipLoading ? 'animate-spin' : ''}`} />
                <span>Check IP</span>
              </button>
            </div>

            {/* Live Connection Status Card */}
            <div className="rounded-xl bg-slate-900 border border-slate-800 p-3.5 space-y-2">
              <div className="flex items-center justify-between text-xs">
                <span className="text-slate-400">Tunnel Status</span>
                <span
                  className={`font-semibold font-mono ${
                    isVpnConnected
                      ? 'text-emerald-400'
                      : connectionState === 'ERROR'
                      ? 'text-red-400'
                      : 'text-slate-300'
                  }`}
                >
                  {connectionState}
                </span>
              </div>

              <div className="grid grid-cols-2 gap-2 pt-1 text-[11px] font-mono tabular-nums">
                <div className="rounded-lg bg-slate-950 border border-slate-800 p-2">
                  <div className="text-[10px] text-slate-500">Detected IP</div>
                  <div className="text-slate-100 truncate mt-0.5">{publicIp || '—'}</div>
                </div>
                <div className="rounded-lg bg-slate-950 border border-slate-800 p-2">
                  <div className="text-[10px] text-slate-500">Tunnel IP</div>
                  <div className="text-emerald-400 truncate mt-0.5">
                    {connectionStats.assignedTunnelIp || 'Disconnected'}
                  </div>
                </div>
              </div>

              {connectionStats.lastError && (
                <div className="text-[11px] text-red-300 bg-red-950/60 border border-red-900 rounded-lg p-2 leading-relaxed">
                  {connectionStats.lastError}
                </div>
              )}
            </div>

            {/* Profile & Protocol Selector */}
            {profiles.length === 0 ? (
              <div className="rounded-xl bg-slate-900 border border-slate-800 p-4 text-center space-y-2.5">
                <p className="text-xs text-slate-300">কোনো VPN প্রোফাইল সেভ করা নেই।</p>
                {onNavigateTab && (
                  <button
                    type="button"
                    onClick={() => onNavigateTab('profiles')}
                    className="w-full py-2 rounded-lg bg-white text-slate-950 text-xs font-bold cursor-pointer"
                  >
                    + Add MikroTik VPN Profile
                  </button>
                )}
              </div>
            ) : (
              <div className="space-y-2.5">
                <div>
                  <label className="block text-[11px] text-slate-400 mb-1">Saved Router Profile</label>
                  <select
                    value={chosenVpnProfile?.id || ''}
                    onChange={(e) => setSelectedVpnId(e.target.value)}
                    className="w-full bg-slate-900 border border-slate-700 rounded-lg px-2.5 py-2 text-xs text-white font-mono focus:outline-none"
                  >
                    {profiles.map((p) => (
                      <option key={p.id} value={p.id}>
                        {p.name} ({p.server})
                      </option>
                    ))}
                  </select>
                </div>

                <div>
                  <label className="block text-[11px] text-slate-400 mb-1">
                    Protocol (Cloud-এ L2TP / SSTP সরাসরি চলে)
                  </label>
                  <div className="grid grid-cols-3 gap-1.5">
                    {(['l2tp', 'sstp', 'pptp'] as const).map((proto) => (
                      <button
                        key={proto}
                        type="button"
                        onClick={() => setSelectedProtocol(proto)}
                        className={`py-2 rounded-lg text-xs font-mono font-semibold border cursor-pointer ${
                          selectedProtocol === proto
                            ? 'bg-white text-slate-950 border-white'
                            : 'bg-slate-900 text-slate-300 border-slate-700 hover:border-slate-500'
                        }`}
                      >
                        {proto.toUpperCase()}
                      </button>
                    ))}
                  </div>
                </div>

                <button
                  type="button"
                  disabled={isVpnConnecting || !chosenVpnProfile}
                  onClick={() => {
                    if (isVpnConnected) {
                      onDisconnectVpn?.();
                    } else if (chosenVpnProfile) {
                      onConnectProfile?.(chosenVpnProfile, selectedProtocol);
                    }
                  }}
                  className={`w-full min-h-[44px] py-2.5 px-4 rounded-xl text-xs font-bold flex items-center justify-center gap-2 cursor-pointer disabled:opacity-50 ${
                    isVpnConnected
                      ? 'bg-red-600 hover:bg-red-500 text-white'
                      : 'bg-emerald-600 hover:bg-emerald-500 text-white'
                  }`}
                >
                  <Power className="w-4 h-4" />
                  <span>
                    {isVpnConnecting
                      ? 'Connecting Tunnel...'
                      : isVpnConnected
                      ? 'Disconnect VPN'
                      : `Connect ${selectedProtocol.toUpperCase()} VPN`}
                  </span>
                </button>

                <p className="text-[10px] text-slate-400 leading-relaxed">
                  নোট: ওয়েব ক্লাউডে MikroTik-এর <strong>Public IP + L2TP বা SSTP</strong> দিয়ে সরাসরি কানেক্ট হয়। PPTP (GRE 47) চালাতে Windows Desktop App (.exe) বা VPS Cloud Emulator ব্যবহার করুন।
                </p>
              </div>
            )}
          </div>
        ) : activeApp === 'browser' ? (
          /* Real Mobile Web Browser App */
          <div className="flex flex-col h-full bg-slate-950">
            <form
              onSubmit={handleBrowserSubmit}
              className="p-2 bg-slate-900 border-b border-slate-800 flex items-center gap-1.5 shrink-0"
            >
              <input
                type="text"
                value={browserInput}
                onChange={(e) => setBrowserInput(e.target.value)}
                placeholder="https://example.com"
                className="flex-1 min-w-0 bg-slate-950 border border-slate-700 rounded-lg px-2.5 py-1.5 text-xs font-mono text-white focus:outline-none focus:border-blue-500"
              />
              <button
                type="submit"
                className="px-2.5 py-1.5 rounded-lg bg-blue-600 hover:bg-blue-500 text-white text-xs font-semibold cursor-pointer shrink-0"
              >
                Go
              </button>
              <a
                href={browserUrl}
                target="_blank"
                rel="noopener noreferrer"
                title="Open in Full Browser Tab"
                className="p-1.5 rounded-lg bg-slate-800 text-slate-300 hover:text-white shrink-0"
              >
                <ExternalLink className="w-3.5 h-3.5" />
              </a>
            </form>

            {/* Quick Bookmarks */}
            <div className="px-2 py-1.5 bg-slate-900/60 border-b border-slate-800 flex items-center gap-1.5 overflow-x-auto shrink-0">
              {QUICK_BOOKMARKS.map((bm) => (
                <button
                  key={bm.url}
                  type="button"
                  onClick={() => {
                    setBrowserInput(bm.url);
                    setBrowserUrl(bm.url);
                    setBrowserError(null);
                    setBrowserKey((k) => k + 1);
                  }}
                  className="px-2 py-1 rounded bg-slate-800 hover:bg-slate-700 text-[10px] text-slate-200 whitespace-nowrap cursor-pointer"
                >
                  {bm.label}
                </button>
              ))}
            </div>

            {browserError && (
              <div className="px-3 py-1.5 bg-red-950 text-red-200 text-[11px]">{browserError}</div>
            )}

            <div className="flex-1 bg-white relative">
              <iframe
                key={`${browserUrl}_${browserKey}`}
                src={browserUrl}
                title="Mobile Web Preview"
                sandbox="allow-scripts allow-same-origin allow-forms allow-popups"
                className="w-full h-full border-0 bg-white"
              />
            </div>

            <div className="px-2.5 py-1 bg-slate-900 border-t border-slate-800 text-[10px] text-slate-400 truncate">
              কিছু সাইট (যেমন Google/Facebook) iframe ব্লক করে — সেক্ষেত্রে উপরের External বাটন বা Cloud Android Stream ব্যবহার করুন।
            </div>
          </div>
        ) : activeApp === 'nettools' ? (
          /* Real Ping & Port Scanner App */
          <div className="p-3.5 space-y-3">
            <div className="flex items-center gap-2">
              <Activity className="w-4 h-4 text-sky-400" />
              <span className="text-xs font-bold text-white">Live Ping &amp; Router Port Check</span>
            </div>

            <div className="space-y-2">
              <input
                type="text"
                value={diagHost}
                onChange={(e) => setDiagHost(e.target.value)}
                placeholder="IP বা Domain (যেমন 8.8.8.8)"
                className="w-full bg-slate-900 border border-slate-700 rounded-lg px-3 py-2 text-xs font-mono text-white focus:outline-none focus:border-sky-500"
              />
              <div className="grid grid-cols-2 gap-2">
                <button
                  type="button"
                  disabled={diagBusy}
                  onClick={() => void handleRunPing()}
                  className="min-h-[40px] py-2 px-3 rounded-lg bg-sky-600 hover:bg-sky-500 disabled:opacity-50 text-white text-xs font-semibold cursor-pointer"
                >
                  {diagBusy ? 'Running...' : 'Ping Host'}
                </button>
                <button
                  type="button"
                  disabled={diagBusy}
                  onClick={() => void handleRunPortScan()}
                  className="min-h-[40px] py-2 px-3 rounded-lg bg-slate-800 hover:bg-slate-700 border border-slate-700 disabled:opacity-50 text-slate-100 text-xs font-semibold cursor-pointer"
                >
                  Scan Ports
                </button>
              </div>
            </div>

            {diagError && (
              <div className="p-2.5 rounded-lg bg-red-950/70 border border-red-800 text-red-200 text-xs flex items-start gap-2">
                <AlertCircle className="w-4 h-4 shrink-0 mt-0.5" />
                <span>{diagError}</span>
              </div>
            )}

            {pingResult && (
              <div className="rounded-xl bg-slate-900 border border-slate-800 p-3 space-y-2 text-[11px] font-mono tabular-nums">
                <div className="flex items-center justify-between text-slate-300 border-b border-slate-800 pb-1.5">
                  <span>{pingResult.host}</span>
                  <span className={pingResult.packetLossPercent < 100 ? 'text-emerald-400' : 'text-red-400'}>
                    Avg {pingResult.stats.avg} ms · Loss {pingResult.packetLossPercent}%
                  </span>
                </div>
                <div className="space-y-1">
                  {pingResult.probes.map((r) => (
                    <div key={r.seq} className="flex items-center justify-between text-slate-400">
                      <span>seq={r.seq}</span>
                      <span className={r.success ? 'text-emerald-300' : 'text-red-400'}>
                        {r.success ? `${r.latencyMs} ms` : r.message || 'timeout'}
                      </span>
                    </div>
                  ))}
                </div>
              </div>
            )}

            {portResults && (
              <div className="rounded-xl bg-slate-900 border border-slate-800 divide-y divide-slate-800 text-[11px] font-mono tabular-nums">
                {portResults.map((pr) => (
                  <div key={pr.port} className="px-3 py-2 flex items-center justify-between">
                    <span className="text-slate-200">TCP :{pr.port}</span>
                    <span
                      className={
                        pr.status === 'OPEN'
                          ? 'text-emerald-400 font-semibold'
                          : pr.status === 'CLOSED'
                          ? 'text-amber-400'
                          : 'text-slate-500'
                      }
                    >
                      {pr.status} · {pr.latencyMs}ms
                    </span>
                  </div>
                ))}
              </div>
            )}
          </div>
        ) : (
          /* Play Store Honest Info & Cloud Stream Bridge */
          <div className="p-4 space-y-4">
            <div className="flex items-center gap-2.5">
              <div className="w-10 h-10 rounded-xl bg-teal-600 text-white flex items-center justify-center shrink-0">
                <ShoppingBag className="w-5 h-5" />
              </div>
              <div>
                <h3 className="text-sm font-bold text-white">Google Play Store</h3>
                <p className="text-[11px] text-slate-400">Android APK Installer Guide</p>
              </div>
            </div>

            <div className="rounded-xl bg-slate-900 border border-slate-800 p-3.5 space-y-2 text-xs text-slate-300 leading-relaxed">
              <div className="flex items-start gap-2">
                <CheckCircle2 className="w-4 h-4 text-emerald-400 shrink-0 mt-0.5" />
                <span>
                  <strong>Instant Mode (VPS ছাড়া):</strong> এখনই YouTube প্লে, MikroTik L2TP/SSTP VPN কানেক্ট, IP চেক ও Ping/Port স্ক্যান ব্যবহার করতে পারছেন।
                </span>
              </div>
              <div className="flex items-start gap-2">
                <Cpu className="w-4 h-4 text-amber-400 shrink-0 mt-0.5" />
                <span>
                  <strong>আসল Google Play Store + APK ইনস্টল:</strong> পুরো Android 13 OS চালাতে একটি KVM VPS (বা নিজের PC)-এ ১-ক্লিক Docker-Android স্ক্রিপ্ট রান করে লিংক বসালেই এই ফোনের স্ক্রিনে আসল Play Store ওপেন হবে।
                </span>
              </div>
            </div>

            <div className="space-y-2">
              <button
                type="button"
                onClick={onOpenSetupScript}
                className="w-full min-h-[42px] py-2.5 px-3 rounded-xl bg-white hover:bg-slate-200 text-slate-950 text-xs font-bold cursor-pointer"
              >
                Open 1-Click Play Store Setup Script
              </button>
              <button
                type="button"
                onClick={onSwitchToCloudStream}
                className="w-full min-h-[42px] py-2.5 px-3 rounded-xl bg-slate-800 hover:bg-slate-700 border border-slate-700 text-slate-100 text-xs font-semibold cursor-pointer"
              >
                Switch to Cloud Android Stream
              </button>
            </div>
          </div>
        )}
      </div>

      {/* Android 3-Button Soft Navigation Bar (Thumb Zone) */}
      <div className="h-11 bg-black border-t border-slate-800/80 grid grid-cols-3 items-center shrink-0">
        <button
          type="button"
          onClick={() => {
            if (showRecents) {
              setShowRecents(false);
            } else {
              setActiveApp('home');
            }
          }}
          title="Back"
          className="h-full flex items-center justify-center text-slate-400 hover:text-white active:bg-slate-900 cursor-pointer"
        >
          <ChevronLeft className="w-5 h-5" />
        </button>
        <button
          type="button"
          onClick={() => {
            setShowRecents(false);
            setActiveApp('home');
          }}
          title="Home"
          className="h-full flex items-center justify-center text-slate-300 hover:text-white active:bg-slate-900 cursor-pointer"
        >
          <Circle className="w-4 h-4" />
        </button>
        <button
          type="button"
          onClick={() => setShowRecents((prev) => !prev)}
          title="Recent Apps"
          className="h-full flex items-center justify-center text-slate-400 hover:text-white active:bg-slate-900 cursor-pointer"
        >
          <Square className="w-3.5 h-3.5" />
        </button>
      </div>
    </div>
  );
};
