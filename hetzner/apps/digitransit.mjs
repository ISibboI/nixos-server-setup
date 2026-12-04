import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { DateTime } from "luxon";
import { z } from "zod";

const zone = "Europe/Helsinki";
const base = "https://api.digitransit.fi";
const routing = base + "/routing/v2/finland/gtfs/v1";
const server = new McpServer({ name: "digitransit", version: "1.0.0" }, {
  instructions: "Use route_public_transport directly with place names for Finnish transit. Use OSM for walking, cycling, driving or shops. For a walking-time limit, route to candidate shops. Compare modes using the same endpoints and time.",
});
const name = z.string().trim().min(1).max(200);
const time = z.string().describe("ISO date and time; local time means Europe/Helsinki.").optional();

function tool(id, description, inputSchema, run) {
  server.registerTool(id, { description, inputSchema, annotations: { readOnlyHint: true } }, async (args) => {
    try {
      const result = await run(args);
      return { content: [{ type: "text", text: JSON.stringify(result) }] };
    } catch (error) {
      return { isError: true, content: [{ type: "text", text: error.message }] };
    }
  });
}

async function request(url, options = {}) {
  const key = process.env.DIGITRANSIT_API_KEY;
  if (!key || key.startsWith("${")) throw new Error("Missing Digitransit subscription key.");
  const response = await fetch(url, {
    ...options, signal: AbortSignal.timeout(15000), redirect: "error",
    headers: { "digitransit-subscription-key": key, "content-type": "application/json" },
  });
  if (!response.ok) throw new Error(`Digitransit returned HTTP ${response.status}.`);
  return response.json();
}

async function query(document, variables) {
  const result = await request(routing, { method: "POST", body: JSON.stringify({ query: document, variables }) });
  if (result.errors?.length) throw new Error(result.errors[0].message);
  return result.data;
}

function localTime(value) {
  if (!value) return DateTime.now().setZone(zone);
  const instant = DateTime.fromISO(value, { zone });
  if (!instant.isValid || !/^\d{4}-\d\d-\d\dT\d\d:\d\d/.test(value)) throw new Error("Use an ISO date and time.");
  if (!/(Z|[+-]\d\d:\d\d)$/i.test(value) &&
      (instant.toFormat("yyyy-MM-dd'T'HH:mm") !== value.slice(0, 16) || instant.getPossibleOffsets().length > 1)) {
    throw new Error("That Helsinki time is skipped or repeated during a clock change. Specify an explicit UTC offset.");
  }
  return instant;
}

async function places(text) {
  const url = new URL("/geocoding/v1/search", base);
  url.search = new URLSearchParams({ text, size: "4", lang: "en" });
  const result = await request(url);
  return result.features.map(({ properties, geometry }) => ({
    label: properties.label, city: properties.locality, latitude: geometry.coordinates[1], longitude: geometry.coordinates[0],
  }));
}

async function resolve(text) {
  const candidates = await places(text);
  if (!candidates.length) throw new Error(`No match for "${text}". Add a city or address.`);
  const first = candidates[0];
  const ambiguous = candidates.some(p => p.city && first.city && p.city !== first.city &&
    !text.toLowerCase().includes(first.city.toLowerCase()) &&
    Math.hypot(p.latitude-first.latitude, p.longitude-first.longitude) > 0.1);
  if (ambiguous) throw new Error("Specify the city or address: " + candidates.map(p => p.label).join(" | "));
  return first;
}

tool("find_place", "Resolve a Finnish place or address. Include city when known.", { query: name }, ({ query }) => places(query));

const clockFields = "scheduledTime estimated { time }";
const placeFields = "name stop { platformCode }";
const alertFields = 'alertEffect alertHeaderText(language:"en")';
const plan = `query($origin:PlanLabeledLocationInput!, $destination:PlanLabeledLocationInput!, $when:PlanDateTimeInput!, $first:Int, $last:Int) {
  planConnection(origin:$origin, destination:$destination, dateTime:$when, first:$first, last:$last) {
    routingErrors { code description }
    edges { node { start end duration numberOfTransfers legs {
      mode distance headsign route { shortName longName }
      from { ${placeFields} } to { ${placeFields} }
      start { ${clockFields} } end { ${clockFields} }
      tripOnServiceDate { realTimeTripState { canceled updated } }
      alerts { ${alertFields} }
      fareProducts { product { name ... on DefaultFareProduct { price { amount currency { code } } } } }
    } } }
  }
}`;
function endpoint({ label, latitude, longitude }) {
  return { label, location: { coordinate: { latitude, longitude } } };
}
function legSummary(leg) {
  const summary = {
    mode: leg.mode, from: leg.from.name, to: leg.to.name,
    scheduledDeparture: leg.start.scheduledTime, scheduledArrival: leg.end.scheduledTime,
  };
  if (leg.mode === "WALK") summary.meters = Math.round(leg.distance);
  if (leg.route) Object.assign(summary, {
    line: leg.route.shortName || leg.route.longName, direction: leg.headsign,
    boardPlatform: leg.from.stop?.platformCode, alightPlatform: leg.to.stop?.platformCode,
    realtime: leg.tripOnServiceDate?.realTimeTripState,
    estimatedDeparture: leg.start.estimated?.time, estimatedArrival: leg.end.estimated?.time,
  });
  if (leg.alerts?.length) summary.alerts = leg.alerts.slice(0, 3);
  if (leg.fareProducts?.length) summary.fareOptions = leg.fareProducts.slice(0, 3).map(f => f.product);
  return summary;
}
tool("route_public_transport", "Plan Finnish public transport between names or addresses. Supply depart-at or arrive-by, or omit both for now.", {
  origin: name, destination: name, departure_time: time, arrival_time: time,
}, async ({ origin, destination, departure_time, arrival_time }) => {
  if (departure_time && arrival_time) throw new Error("Choose either departure_time or arrival_time.");
  const instant = localTime(departure_time || arrival_time).toISO();
  const [a, b] = await Promise.all([resolve(origin), resolve(destination)]);
  const { planConnection } = await query(plan, { origin: endpoint(a), destination: endpoint(b),
    ...(arrival_time ? { when: { latestArrival: instant }, last: 2 } : { when: { earliestDeparture: instant }, first: 2 }) });
  return { from: a.label, to: b.label, errors: planConnection.routingErrors,
    itineraries: planConnection.edges.slice(0, 2).map(({ node }) => ({
      departure: node.start, arrival: node.end, minutes: Math.round(node.duration / 60),
      transfers: node.numberOfTransfers, legs: node.legs.map(legSummary),
    })) };
});

tool("departures", "Next departures at stops within 600 m of a place, including cancellations.", { place: name, time }, async ({ place, time }) => {
  const p = await resolve(place);
  const { stopsByRadius } = await query(`query($lat:Float!, $lon:Float!, $at:Long!) {
    stopsByRadius(lat:$lat, lon:$lon, radius:600, first:8) { edges { node { stop {
      name platformCode stoptimesWithoutPatterns(startTime:$at, numberOfDepartures:6, omitCanceled:false, omitNonPickups:true) {
        serviceDay scheduledDeparture realtimeDeparture realtime realtimeState headsign trip { routeShortName }
      }
    } } } }
  }`, { lat:p.latitude, lon:p.longitude, at:Math.floor(localTime(time).toSeconds()) });
  const rows = stopsByRadius.edges.flatMap(({node:{stop}}) => stop.stoptimesWithoutPatterns.map(d => {
    const fromMidnight = seconds => DateTime.fromSeconds(d.serviceDay + seconds, {zone}).toISO();
    return { stop:stop.name, platform:stop.platformCode, line:d.trip.routeShortName, direction:d.headsign,
      scheduled:fromMidnight(d.scheduledDeparture), estimated:d.realtime ? fromMidnight(d.realtimeDeparture) : undefined, state:d.realtimeState };
  }));
  rows.sort((a,b) => Date.parse(a.estimated || a.scheduled) - Date.parse(b.estimated || b.scheduled));
  return { place:p.label, departures:rows.slice(0, 12) };
});

tool("transit_disruptions", "Active disruption notices across the network, or for a line by name.", { line:name.optional() }, async ({line}) => {
  if (line) {
    const {routes} = await query(`query($line:String!) {routes(name:$line) {shortName longName alerts { ${alertFields} }}}`, {line});
    return { routes: routes.filter(r => [r.shortName,r.longName].some(n => n?.toLowerCase() === line.toLowerCase()))
      .slice(0,12).map(r => ({ ...r, alerts:r.alerts.slice(0,4) })) };
  }
  const { alertsConnection } = await query(`{alertsConnection(first:10) {pageInfo {hasNextPage} edges {node { ${alertFields} }}}}`, {});
  return { alerts:alertsConnection.edges.map(e => e.node), more:alertsConnection.pageInfo.hasNextPage };
});
await server.connect(new StdioServerTransport());
