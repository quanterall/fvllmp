import React, { useState, useEffect } from 'react';
import {
  BarChart, Bar, LineChart, Line, PieChart, Pie, Cell,
  XAxis, YAxis, CartesianGrid, Tooltip, Legend, ResponsiveContainer,
  Table, TableBody, TableCell, TableContainer, TableHead, TableRow, Paper
} from 'recharts';
import './DashboardStyles.css';

const API_BASE = 'http://localhost:8002';

const COLORS = {
  primary: '#3b82f6',
  success: '#10b981',
  warning: '#f59e0b',
  danger: '#ef4444',
  gray: '#6b7280',
  light: '#f3f4f6',
  dark: '#1f2937'
};

/**
 * Enhanced vLLM Proxy Dashboard
 * 
 * Features:
 * - Per-project/team resource visualization
 * - Federation peer management
 * - Real-time metrics and monitoring
 * - Resource quota controls
 * - Multi-DGX federation overview
 */
export function VLLMProxyDashboard() {
  const [metrics, setMetrics] = useState(null);
  const [projects, setProjects] = useState([]);
  const [teams, setTeams] = useState([]);
  const [peers, setPeers] = useState([]);
  const [vllmStatus, setVllmStatus] = useState(null);
  const [selectedTab, setSelectedTab] = useState('overview');
  const [federationReserve, setFederationReserve] = useState(20);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState(null);

  // Poll metrics every 3 seconds
  useEffect(() => {
    const interval = setInterval(fetchAllMetrics, 3000);
    fetchAllMetrics(); // Initial load
    return () => clearInterval(interval);
  }, []);

  const fetchAllMetrics = async () => {
    try {
      const [metricsRes, schedRes, fedRes, statusRes] = await Promise.all([
        fetch(`${API_BASE}/metrics`).then(r => r.json()),
        fetch(`${API_BASE}/scheduler`).then(r => r.json()),
        fetch(`${API_BASE}/federation`).then(r => r.json()).catch(() => ({})),
        fetch(`${API_BASE}/vllm/status`).then(r => r.json()).catch(() => ({}))
      ]);

      setMetrics(metricsRes);
      setPeers(fedRes.peers || []);
      setVllmStatus(statusRes);

      // Parse projects from sessions
      if (metricsRes.sessions) {
        const projectStats = aggregateProjectStats(metricsRes.sessions);
        setProjects(projectStats);
      }

      setLoading(false);
      setError(null);
    } catch (err) {
      setError(err.message);
      setLoading(false);
    }
  };

  const aggregateProjectStats = (sessions) => {
    const projects = {};
    sessions.forEach(session => {
      const key = session.project_key || 'unknown';
      if (!projects[key]) {
        projects[key] = {
          name: session.project_name || key,
          key,
          tokens_used: 0,
          compactions: 0,
          uptime_seconds: 0,
          request_count: 0,
          error_count: 0
        };
      }
      projects[key].tokens_used += session.estimated_tokens || 0;
      projects[key].compactions += session.compaction_count || 0;
      projects[key].request_count += 1;
      projects[key].error_count += session.error_count || 0;
    });
    return Object.values(projects);
  };

  const handleFederationReserveChange = async (newPercent) => {
    setFederationReserve(newPercent);
    try {
      await fetch(`${API_BASE}/admin/federation-reserve`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ percent: newPercent })
      });
    } catch (err) {
      console.error('Failed to update federation reserve:', err);
    }
  };

  if (loading) {
    return <div className="dashboard-loading">Loading vLLM Proxy Dashboard...</div>;
  }

  return (
    <div className="dashboard-container">
      <HeaderBar metrics={metrics} />
      
      <nav className="tab-navigation">
        {['overview', 'projects', 'teams', 'federation', 'settings'].map(tab => (
          <button
            key={tab}
            className={`tab-button ${selectedTab === tab ? 'active' : ''}`}
            onClick={() => setSelectedTab(tab)}
          >
            {tab.toUpperCase()}
          </button>
        ))}
      </nav>

      <div className="dashboard-content">
        {error && <div className="error-banner">{error}</div>}

        {selectedTab === 'overview' && (
          <OverviewTab metrics={metrics} projects={projects} />
        )}

        {selectedTab === 'projects' && (
          <ProjectsTab projects={projects} metrics={metrics} />
        )}

        {selectedTab === 'teams' && (
          <TeamsTab teams={teams} />
        )}

        {selectedTab === 'federation' && (
          <FederationTab
            peers={peers}
            reserve={federationReserve}
            onReserveChange={handleFederationReserveChange}
            metrics={metrics}
          />
        )}

        {selectedTab === 'settings' && (
          <SettingsTab vllmStatus={vllmStatus} />
        )}
      </div>
    </div>
  );
}

/**
 * Header with overall proxy status
 */
function HeaderBar({ metrics }) {
  const uptime = metrics?.stats?.uptime_seconds || 0;
  const uptimeStr = formatUptime(uptime);
  const totalRequests = metrics?.stats?.requests || 0;
  const avgLatency = metrics?.stats?.avg_latency_ms || 0;

  return (
    <div className="header-bar">
      <div className="header-title">
        <h1>🚀 vLLM Proxy Control Center</h1>
        <p className="header-subtitle">Multi-DGX AI Inference Gateway</p>
      </div>
      
      <div className="header-stats">
        <StatCard
          label="Uptime"
          value={uptimeStr}
          icon="⏱️"
          status="ok"
        />
        <StatCard
          label="Total Requests"
          value={totalRequests.toLocaleString()}
          icon="📊"
          status="ok"
        />
        <StatCard
          label="Avg Latency"
          value={`${avgLatency}ms`}
          icon="⚡"
          status={avgLatency < 500 ? 'ok' : 'warning'}
        />
      </div>
    </div>
  );
}

function StatCard({ label, value, icon, status }) {
  return (
    <div className={`stat-card stat-${status}`}>
      <div className="stat-icon">{icon}</div>
      <div className="stat-content">
        <div className="stat-label">{label}</div>
        <div className="stat-value">{value}</div>
      </div>
    </div>
  );
}

/**
 * Overview Tab: High-level metrics and alerts
 */
function OverviewTab({ metrics, projects }) {
  const scheduler = metrics?.scheduler || {};
  const inFlight = scheduler.in_flight_total || 0;
  const maxConcurrent = scheduler.max_concurrent || 2;
  const queueDepth = scheduler.queue_depth || 0;
  const utilizationPercent = (inFlight * 100) / maxConcurrent;

  const chartData = [
    { name: 'Active Requests', value: inFlight },
    { name: 'Available Capacity', value: Math.max(0, maxConcurrent - inFlight) }
  ];

  return (
    <div className="tab-content">
      <div className="metrics-grid">
        <div className="metric-box">
          <h3>Scheduler Status</h3>
          <div className="metric-value">{inFlight}/{maxConcurrent}</div>
          <div className="metric-label">Active Requests</div>
          <ProgressBar value={utilizationPercent} />
        </div>

        <div className="metric-box">
          <h3>Queue Depth</h3>
          <div className="metric-value">{queueDepth}</div>
          <div className="metric-label">Waiting Requests</div>
        </div>

        <div className="metric-box">
          <h3>Active Sessions</h3>
          <div className="metric-value">{projects.length}</div>
          <div className="metric-label">Projects</div>
        </div>

        <div className="metric-box">
          <h3>System Health</h3>
          <div className="health-indicator">
            {inFlight < maxConcurrent * 0.8 ? '✅ Healthy' : '⚠️ High Load'}
          </div>
        </div>
      </div>

      <div className="charts-grid">
        <div className="chart-container">
          <h3>Resource Utilization</h3>
          <ResponsiveContainer width="100%" height={300}>
            <BarChart data={chartData}>
              <CartesianGrid strokeDasharray="3 3" />
              <XAxis dataKey="name" />
              <YAxis />
              <Tooltip />
              <Bar dataKey="value" fill={COLORS.primary} />
            </BarChart>
          </ResponsiveContainer>
        </div>

        <div className="chart-container">
          <h3>Request Distribution by Project</h3>
          <ProjectDistributionChart projects={projects} />
        </div>
      </div>

      <div className="alerts-section">
        <h3>⚠️ Alerts & Warnings</h3>
        <AlertsList scheduler={scheduler} projects={projects} />
      </div>
    </div>
  );
}

/**
 * Projects Tab: Per-project resource allocation and usage
 */
function ProjectsTab({ projects, metrics }) {
  const [editingQuota, setEditingQuota] = useState(null);
  const [quotaValues, setQuotaValues] = useState({});

  const handleQuotaChange = async (projectKey, newLimit) => {
    try {
      await fetch(`${API_BASE}/admin/project-quota`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          project_key: projectKey,
          max_tokens_per_request: newLimit
        })
      });
      setEditingQuota(null);
    } catch (err) {
      console.error('Failed to update quota:', err);
    }
  };

  return (
    <div className="tab-content">
      <h2>Project Resource Allocation</h2>
      <p className="section-description">
        View and manage per-project token budgets, compaction limits, and session lifetimes.
      </p>

      <div className="projects-grid">
        {projects.map(project => (
          <ProjectCard
            key={project.key}
            project={project}
            onEditQuota={setEditingQuota}
            isEditing={editingQuota === project.key}
            onSaveQuota={(limit) => handleQuotaChange(project.key, limit)}
          />
        ))}
      </div>

      {projects.length === 0 && (
        <div className="empty-state">
          <p>No active projects. Start a Claude Code session to see projects appear here.</p>
        </div>
      )}

      <div className="table-container">
        <h3>Detailed Project Metrics</h3>
        <TableContainer component={Paper}>
          <Table>
            <TableHead>
              <TableRow>
                <TableCell>Project</TableCell>
                <TableCell align="right">Tokens Used</TableCell>
                <TableCell align="right">Compactions</TableCell>
                <TableCell align="right">Requests</TableCell>
                <TableCell align="right">Errors</TableCell>
                <TableCell align="right">Uptime</TableCell>
              </TableRow>
            </TableHead>
            <TableBody>
              {projects.map(p => (
                <TableRow key={p.key}>
                  <TableCell>{p.name}</TableCell>
                  <TableCell align="right">{p.tokens_used.toLocaleString()}</TableCell>
                  <TableCell align="right">{p.compactions}</TableCell>
                  <TableCell align="right">{p.request_count}</TableCell>
                  <TableCell align="right" className={p.error_count > 0 ? 'text-danger' : ''}>
                    {p.error_count}
                  </TableCell>
                  <TableCell align="right">{formatUptime(p.uptime_seconds)}</TableCell>
                </TableRow>
              ))}
            </TableBody>
          </Table>
        </TableContainer>
      </div>
    </div>
  );
}

/**
 * Individual project card with quota controls
 */
function ProjectCard({ project, onEditQuota, isEditing, onSaveQuota }) {
  const [quotaInput, setQuotaInput] = useState(project.quota_limit || 4096);

  return (
    <div className="project-card">
      <div className="card-header">
        <h3>{project.name}</h3>
        <span className="project-key">{project.key}</span>
      </div>

      <div className="card-stats">
        <div className="stat">
          <span className="label">Tokens</span>
          <span className="value">{project.tokens_used}</span>
        </div>
        <div className="stat">
          <span className="label">Compactions</span>
          <span className="value">{project.compactions}</span>
        </div>
        <div className="stat">
          <span className="label">Requests</span>
          <span className="value">{project.request_count}</span>
        </div>
      </div>

      <div className="card-quota">
        {isEditing ? (
          <div className="quota-edit">
            <input
              type="number"
              value={quotaInput}
              onChange={(e) => setQuotaInput(e.target.value)}
              placeholder="Max tokens"
            />
            <button onClick={() => onSaveQuota(parseInt(quotaInput))}>Save</button>
            <button onClick={() => onEditQuota(null)}>Cancel</button>
          </div>
        ) : (
          <button className="quota-button" onClick={() => onEditQuota(project.key)}>
            Edit Quota
          </button>
        )}
      </div>
    </div>
  );
}

/**
 * Teams Tab: Team-level aggregated quotas
 */
function TeamsTab({ teams }) {
  return (
    <div className="tab-content">
      <h2>Team Resource Quotas</h2>
      <p className="section-description">
        Allocate shared resource budgets to teams. Individual projects inherit from team quotas.
      </p>

      {teams.length === 0 ? (
        <div className="empty-state">
          <p>No teams configured. Add teams in settings.</p>
        </div>
      ) : (
        <div className="teams-grid">
          {teams.map(team => (
            <TeamCard key={team.id} team={team} />
          ))}
        </div>
      )}
    </div>
  );
}

function TeamCard({ team }) {
  const percentUsed = (team.tokens_used * 100) / team.max_tokens_concurrent;
  
  return (
    <div className="team-card">
      <h3>{team.name}</h3>
      <div className="team-quota">
        <div className="quota-label">Token Budget</div>
        <ProgressBar value={percentUsed} />
        <div className="quota-detail">
          {team.tokens_used} / {team.max_tokens_concurrent} tokens
        </div>
      </div>
    </div>
  );
}

/**
 * Federation Tab: Peer management and reserve allocation
 */
function FederationTab({ peers, reserve, onReserveChange, metrics }) {
  const [showPeerForm, setShowPeerForm] = useState(false);

  return (
    <div className="tab-content">
      <h2>Multi-DGX Federation</h2>
      <p className="section-description">
        Manage federation peers and allocate local capacity for peer offloading.
      </p>

      <div className="federation-controls">
        <div className="reserve-control">
          <h3>Federation Reserve</h3>
          <p>Reserve % of local GPU capacity for peer requests</p>
          <div className="reserve-slider">
            <input
              type="range"
              min="0"
              max="50"
              value={reserve}
              onChange={(e) => onReserveChange(parseInt(e.target.value))}
            />
            <span className="reserve-value">{reserve}%</span>
          </div>
          <div className="reserve-info">
            <p>Reserved: {reserve}% of max_vllm_concurrent</p>
            <p>Local use: {100 - reserve}%</p>
          </div>
        </div>

        <button
          className="add-peer-button"
          onClick={() => setShowPeerForm(!showPeerForm)}
        >
          + Add Federation Peer
        </button>
      </div>

      {showPeerForm && <AddPeerForm onClose={() => setShowPeerForm(false)} />}

      <h3>Connected Peers</h3>
      {peers.length === 0 ? (
        <div className="empty-state">
          <p>No federation peers configured.</p>
        </div>
      ) : (
        <div className="peers-grid">
          {peers.map(peer => (
            <PeerCard key={peer.name} peer={peer} />
          ))}
        </div>
      )}

      <FederationMetricsChart metrics={metrics} />
    </div>
  );
}

function PeerCard({ peer }) {
  const statusColor = {
    available: '#10b981',
    busy: '#f59e0b',
    unreachable: '#ef4444'
  };

  const inFlightPercent = (peer.in_flight * 100) / peer.max_concurrent;

  return (
    <div className="peer-card">
      <div className="peer-header">
        <h4>{peer.name}</h4>
        <span
          className="status-badge"
          style={{ backgroundColor: statusColor[peer.status] }}
        >
          {peer.status}
        </span>
      </div>

      <div className="peer-stats">
        <div className="peer-stat">
          <span className="label">URL</span>
          <span className="value">{peer.url}</span>
        </div>
        <div className="peer-stat">
          <span className="label">In Flight</span>
          <span className="value">{peer.in_flight}/{peer.max_concurrent}</span>
        </div>
        <div className="peer-stat">
          <span className="label">Queue</span>
          <span className="value">{peer.queue_depth}</span>
        </div>
      </div>

      <ProgressBar value={inFlightPercent} />
      <div className="peer-last-check">
        Last checked: {formatTimestamp(peer.last_checked_s)}
      </div>
    </div>
  );
}

function AddPeerForm({ onClose }) {
  const [formData, setFormData] = useState({ name: '', url: '', token: '' });

  const handleSubmit = async (e) => {
    e.preventDefault();
    try {
      await fetch(`${API_BASE}/admin/federation-peer`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(formData)
      });
      onClose();
    } catch (err) {
      console.error('Failed to add peer:', err);
    }
  };

  return (
    <div className="peer-form">
      <h4>Add Federation Peer</h4>
      <form onSubmit={handleSubmit}>
        <input
          type="text"
          placeholder="Peer name"
          value={formData.name}
          onChange={(e) => setFormData({ ...formData, name: e.target.value })}
        />
        <input
          type="url"
          placeholder="http://dgx-peer:8002"
          value={formData.url}
          onChange={(e) => setFormData({ ...formData, url: e.target.value })}
        />
        <input
          type="password"
          placeholder="Federation token"
          value={formData.token}
          onChange={(e) => setFormData({ ...formData, token: e.target.value })}
        />
        <button type="submit">Add Peer</button>
        <button type="button" onClick={onClose}>Cancel</button>
      </form>
    </div>
  );
}

/**
 * Settings Tab: Configuration and control
 */
function SettingsTab({ vllmStatus }) {
  return (
    <div className="tab-content">
      <h2>Proxy Settings</h2>

      <div className="settings-section">
        <h3>vLLM Configuration</h3>
        <div className="setting-item">
          <label>vLLM Process Status</label>
          <div className="setting-value">
            {vllmStatus?.running ? '✅ Running' : '❌ Stopped'}
          </div>
        </div>
        <div className="setting-buttons">
          <button>Restart vLLM</button>
          <button>View Logs</button>
        </div>
      </div>

      <div className="settings-section">
        <h3>Memory Backend</h3>
        <div className="setting-item">
          <label>Current Backend</label>
          <div className="setting-value">TrajRAG</div>
        </div>
        <div className="setting-buttons">
          <button>Disable Memory</button>
        </div>
      </div>

      <div className="settings-section">
        <h3>Resource Management</h3>
        <div className="setting-item">
          <label>Max vLLM Concurrent</label>
          <input type="number" defaultValue="2" />
        </div>
        <div className="setting-item">
          <label>Queue Timeout (ms)</label>
          <input type="number" defaultValue="30000" />
        </div>
        <button>Save Settings</button>
      </div>
    </div>
  );
}

/**
 * Helper Components
 */

function ProgressBar({ value }) {
  const getColor = () => {
    if (value < 50) return COLORS.success;
    if (value < 80) return COLORS.warning;
    return COLORS.danger;
  };

  return (
    <div className="progress-bar">
      <div
        className="progress-fill"
        style={{
          width: `${Math.min(value, 100)}%`,
          backgroundColor: getColor()
        }}
      />
      <span className="progress-label">{Math.round(value)}%</span>
    </div>
  );
}

function ProjectDistributionChart({ projects }) {
  const data = projects.slice(0, 5).map(p => ({
    name: p.name,
    requests: p.request_count
  }));

  return (
    <ResponsiveContainer width="100%" height={300}>
      <PieChart>
        <Pie
          data={data}
          dataKey="requests"
          nameKey="name"
          cx="50%"
          cy="50%"
          outerRadius={100}
          label
        >
          {data.map((entry, index) => (
            <Cell key={`cell-${index}`} fill={Object.values(COLORS)[index % 4]} />
          ))}
        </Pie>
        <Tooltip />
      </PieChart>
    </ResponsiveContainer>
  );
}

function FederationMetricsChart({ metrics }) {
  const fedMetrics = [
    { name: 'Local Requests', value: metrics?.stats?.requests || 0 },
    { name: 'Federated Requests', value: metrics?.stats?.federated_requests || 0 }
  ];

  return (
    <div className="chart-container">
      <h3>Federation Load Distribution</h3>
      <ResponsiveContainer width="100%" height={300}>
        <BarChart data={fedMetrics}>
          <CartesianGrid strokeDasharray="3 3" />
          <XAxis dataKey="name" />
          <YAxis />
          <Tooltip />
          <Bar dataKey="value" fill={COLORS.primary} />
        </BarChart>
      </ResponsiveContainer>
    </div>
  );
}

function AlertsList({ scheduler, projects }) {
  const alerts = [];

  if (scheduler.in_flight_total >= scheduler.max_concurrent * 0.9) {
    alerts.push({
      type: 'warning',
      message: '⚠️ Scheduler nearing capacity'
    });
  }

  if (scheduler.queue_depth > 5) {
    alerts.push({
      type: 'danger',
      message: `🔴 ${scheduler.queue_depth} requests waiting in queue`
    });
  }

  if (projects.some(p => p.error_count > 0)) {
    alerts.push({
      type: 'warning',
      message: '⚠️ Some projects have recent errors'
    });
  }

  if (alerts.length === 0) {
    alerts.push({
      type: 'success',
      message: '✅ All systems operating normally'
    });
  }

  return (
    <div className="alerts-list">
      {alerts.map((alert, idx) => (
        <div key={idx} className={`alert alert-${alert.type}`}>
          {alert.message}
        </div>
      ))}
    </div>
  );
}

/**
 * Utility Functions
 */

function formatUptime(seconds) {
  if (!seconds) return '0s';
  const days = Math.floor(seconds / 86400);
  const hours = Math.floor((seconds % 86400) / 3600);
  const mins = Math.floor((seconds % 3600) / 60);
  
  if (days > 0) return `${days}d ${hours}h`;
  if (hours > 0) return `${hours}h ${mins}m`;
  return `${mins}m`;
}

function formatTimestamp(seconds) {
  if (!seconds) return 'never';
  const elapsed = Math.floor(Date.now() / 1000) - seconds;
  if (elapsed < 60) return 'just now';
  if (elapsed < 3600) return `${Math.floor(elapsed / 60)}m ago`;
  if (elapsed < 86400) return `${Math.floor(elapsed / 3600)}h ago`;
  return `${Math.floor(elapsed / 86400)}d ago`;
}

export default VLLMProxyDashboard;
