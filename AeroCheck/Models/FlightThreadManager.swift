import Combine
import Foundation
import CoreLocation

/// Owns the flight threads: creation, task state, persistence and the two reminders.
///
/// Mirrors `FlightPlanManager`'s shape on purpose — `ObservableObject` + `@Published`, the collection
/// in files via `DataPersistenceManager`, the "which one am I following" pointer in `UserDefaults`,
/// and an injectable `defaults:` because the test host shares the app's bundle id (a test that wrote
/// to `.standard` once left a synthetic plan showing as ACTIVE in the real app on that simulator).
/// `persistence:` is injectable for the same reason: `.shared` is the host app's own datastore, and a
/// test manager's `saveTrips` replaced the simulator app's `trips.json` with the test's one trip.
@MainActor
class FlightThreadManager: ObservableObject {

    // MARK: - Published Properties

    @Published var threads: [FlightThread] = []
    /// The thread currently being followed. At most one: a pilot flies one flight at a time, and a
    /// second "current" thread would make the Home strip ambiguous.
    @Published var currentThreadId: UUID?
    /// Set when a landing closes a thread that still has an open flight plan; drives the urgent
    /// banner. Cleared when the pilot acts on it.
    @Published var openFlightPlanNotice: OpenFlightPlanNotice?
    /// Set when a circuit session ends with no thread to close out; drives the offer banner. (v5.x)
    @Published var circuitCloseOutOffer: CircuitCloseOutOffer?
    /// Multi-leg trips. Few and small, so they load and save as one file. (v5.x)
    @Published var trips: [Trip] = []
    /// True once the on-disk threads have arrived.
    ///
    /// Load is async (iCloud), so before it finishes EVERY plan looks unfollowed. Anything that
    /// decides a plan's fate by "does a flight reference it" must wait for this, or it would strip
    /// the dates off flights that do exist. (v5.x)
    @Published private(set) var hasLoadedThreads = false

    /// True once the on-disk trips have arrived. Set independently of `hasLoadedThreads` because
    /// the two loads land at different times, and a leg is invisible in both lists while its trip
    /// is missing — so anything that renders the flights list needs to know about this one too.
    @Published private(set) var hasLoadedTrips = false

    // MARK: - Private Properties

    private let currentThreadKey = "currentFlightThreadId"
    private let persistence: DataPersistenceManager
    /// Loads what a store move brings in ("Sync to iCloud" switched), see `init`.
    private var datastoreMoves: AnyCancellable?
    private let defaults: UserDefaults
    private let notifications: NotificationService
    /// Mirrors `AppSettings.enableCostTracking`. Held here rather than reached for, because the task
    /// engine is pure and the manager is what owns the side of the app that knows about settings.
    /// The app keeps it in step; it defaults to on so a manager built in a test behaves normally.
    var tracksCost: Bool = true

    /// Snapshot of each thread as last persisted, for dirty detection (same idea as the plan manager).
    private var lastPersisted: [UUID: FlightThread] = [:]

    /// The notifications this manager schedules through: the app's, or an inert one (a dry run's world).
    /// `FlightCreator` asks the same for permission. (6.4.0)
    var notificationService: NotificationService { notifications }

    // MARK: - Initialization

    init(defaults: UserDefaults = .standard,
         notifications: NotificationService? = nil,
         persistence: DataPersistenceManager? = nil) {
        self.defaults = defaults
        self.notifications = notifications ?? NotificationService.shared
        self.persistence = persistence ?? DataPersistenceManager.shared
        loadCurrentThreadPointer()
        // The trip load is the first link of the trip write chain, so a trip formed while it is
        // still reading (it is iCloud-backed and can take seconds) waits for it: see `saveTrips`.
        let tripLoad: Task<Void, Never> = Task { [weak self] in await self?.loadTrips() }
        tripWriteChain = tripLoad
        Task { [weak self] in
            // Trips FIRST: `hasLoadedThreads` is what the flights list waits on, and a leg whose
            // trip has not arrived yet appears in neither the standalone list nor the trip list.
            // Loading trips after it meant a window where the app said "loaded" and the legs were
            // simply absent. (review F10)
            await tripLoad.value
            await self?.loadThreadsAsync()
        }
        // "Sync to iCloud" moved the datastore: the trips and threads the other store adds join
        // the ones in memory (both loads merge by id). The trip load goes on the write chain, as at
        // launch, so no save writes a trips.json that lacks them.
        datastoreMoves = NotificationCenter.default
            .publisher(for: .datastoreLocationDidChange, object: self.persistence)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let previous = self.tripWriteChain
                let tripLoad: Task<Void, Never> = Task { [weak self] in
                    await previous?.value
                    await self?.loadTrips()
                }
                self.tripWriteChain = tripLoad
                Task { [weak self] in
                    await tripLoad.value
                    await self?.loadThreadsAsync()
                }
            }
    }

    // MARK: - Derived

    var currentThread: FlightThread? {
        guard let id = currentThreadId else { return nil }
        return threads.first { $0.id == id }
    }

    /// Threads still owing the pilot something, newest first — what the Home strip counts.
    var unfinishedThreads: [FlightThread] {
        threads.filter { !$0.isFinished }.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// The most recent thread waiting on close-out work.
    var threadAwaitingCloseOut: FlightThread? {
        threads
            .filter { $0.state == .closeOut }
            .sorted { $0.updatedAt > $1.updatedAt }
            .first
    }

    func thread(withId id: UUID) -> FlightThread? { threads.first { $0.id == id } }

    func thread(forFlightId flightId: UUID) -> FlightThread? { threads.first { $0.flightId == flightId } }

    func thread(forPlanId planId: UUID) -> FlightThread? {
        threads.first { $0.flightPlanId == planId && !$0.isFinished }
    }

    // MARK: - Creation

    /// Start following a flight. Returns the new thread, and makes it the current one.
    ///
    /// `profile` decides how much admin the thread carries: `.local` is the circuit-session version
    /// (weather, DABS, logbook, debrief) and `.full` is the cross-country bracket.
    @discardableResult
    func createThread(from plan: FlightPlan?,
                      profile: ThreadProfile = .full,
                      routeLabel: String? = nil,
                      aircraftRegistration: String? = nil,
                      pprIdents: [String]? = nil,
                      destinationFuels: [String]? = nil) -> FlightThread {
        var thread = FlightThread(
            flightPlanId: plan?.id,
            profile: profile,
            routeLabel: routeLabel ?? Self.routeLabel(for: plan),
            aircraftRegistration: aircraftRegistration ?? plan?.aircraftRegistration,
            // The FIRM time only: a later trip leg's estimated departure prints ETOs on its nav log,
            // but must not arm a preparation reminder or make the leg "today's flight" on its own.
            scheduledDeparture: plan?.firmDepartureTime
        )
        var context = Self.context(for: plan, profile: profile)
        context.tracksCost = tracksCost
        context.pprIdents = pprIdents ?? Self.pprIdents(on: plan, fallingBackTo: [])
        context.destinationFuels = destinationFuels ?? Self.destinationFuels(on: plan)
        thread.countries = context.countries
        thread.homeCountry = context.homeCountry
        thread.arrivalIdent = context.arrivalIdent
        thread.arrivalCountry = context.arrivalCountry
        thread.tasks = ThreadTaskEngine.generate(context: context)
        thread.settleReadiness()

        threads.insert(thread, at: 0)
        currentThreadId = thread.id
        saveCurrentThreadPointer()
        saveThreads()

        if let departure = thread.scheduledDeparture {
            Task { [notifications] in
                await notifications.schedulePreparationReminder(threadId: thread.id,
                                                                routeLabel: thread.routeLabel,
                                                                departure: departure)
            }
        }
        return thread
    }

    /// Rebuild from the plan as it is NOW, preserving everything the pilot has ticked.
    ///
    /// `weatherSummary` and `pprIdents` used to be the caller's to supply, and defaulted to
    /// nil/empty — so any caller that did not know to pass them would have silently erased the
    /// weather detail and every PPR row. Both are derivable, so this derives them: from the route
    /// for PPR and the destination's fuel grades, and from the existing task for the weather summary
    /// the pilot's own briefing produced. A regeneration can now never lose context.
    func regenerateTasks(threadId: UUID,
                         plan: FlightPlan?,
                         weatherSummary: String? = nil,
                         pprIdents: [String]? = nil) {
        guard let index = threads.firstIndex(where: { $0.id == threadId }) else { return }
        let existing = threads[index].tasks
        var context = Self.context(for: plan, profile: threads[index].profile)
        context.tracksCost = tracksCost
        context.isLeg = threads[index].tripId != nil
        context.weatherSummary = weatherSummary
            ?? existing.first { $0.key == .weatherBriefed }?.detail
        context.pprIdents = pprIdents
            ?? Self.pprIdents(on: plan, fallingBackTo: existing)
        context.destinationFuels = Self.destinationFuels(on: plan)
        context.flightPlanFiled = threads[index].flightPlanFiledAt != nil
        // Once flown, the landing fees are those of the aerodromes actually landed at. (6.11.0)
        if let landed = threads[index].landedIdents {
            context.feeIdents = landed.filter(Self.looksLikeICAO)
        }
        // Filed, and still not gone: red again until the plan is delayed and ticked anew.
        if context.flightPlanFiled, threads[index].flightId == nil,
           let late = Self.flightPlanLateAt(plan: plan, rules: context.registry?.flightPlan,
                                            departureCountry: context.departureCountry) {
            context.flightPlanLate = FlightClock.now >= late
        }
        planNeeds[threadId] = context.planNeed
        if context.flightPlanLate { lateFlightPlans.insert(threadId) } else { lateFlightPlans.remove(threadId) }
        let regenerated = ThreadTaskEngine.generate(context: context, existing: existing)

        // Bail out when nothing actually changed.
        //
        // Regeneration runs on every plan publish and on the flight screen's appearance, and it used
        // to rewrite the task array and `touch()` the thread REGARDLESS — so a screen the pilot was
        // reading had its list replaced, and `unfinishedThreads` (sorted by `updatedAt`) reordered,
        // for no change at all. Replacing rows underneath a finger is a plausible cause of the crash
        // reported when ticking a task on a freshly created flight, and it is churn worth removing
        // either way. (device pass)
        let arrivalChanged = plan != nil && (threads[index].arrivalIdent != context.arrivalIdent
                                             || threads[index].arrivalCountry != context.arrivalCountry)
        guard regenerated != existing
                || threads[index].countries != context.countries
                || threads[index].homeCountry != context.homeCountry
                || arrivalChanged
                || (plan != nil && plan?.firmDepartureTime != threads[index].scheduledDeparture)
        else { return }

        threads[index].countries = context.countries
        threads[index].homeCountry = context.homeCountry
        if plan != nil {
            threads[index].arrivalIdent = context.arrivalIdent
            threads[index].arrivalCountry = context.arrivalCountry
        }
        threads[index].tasks = regenerated
        if let plan { estimatedDepartures[threadId] = plan.departureIsEstimate == true ? plan.plannedDepartureTime : nil }
        settleReadiness(at: index)

        // The cached departure drives "is this today?" and the preparation reminder. Left stale it
        // reads a date the plan no longer has, which is how a flight moved to tomorrow kept being
        // offered as today's. (device pass)
        let previousDeparture = threads[index].scheduledDeparture
        if let plan, plan.firmDepartureTime != previousDeparture {
            threads[index].scheduledDeparture = plan.firmDepartureTime
            reschedulePreparationReminder(at: index, from: previousDeparture)
            followTripStart(of: threads[index])
        }
        threads[index].touch()
        saveThreads()
    }

    /// Re-derive every unfinished flight's AUTO rows from the plans as they now stand.
    ///
    /// Cheap: the engine is pure, the thread count is small, and `saveThreads` is dirty-diffed, so a
    /// regeneration that changes nothing writes nothing.
    func refreshTasks(from plans: [FlightPlan]) {
        let byId = Dictionary(plans.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for thread in threads where !thread.isFinished {
            guard let planId = thread.flightPlanId, let plan = byId[planId] else { continue }
            regenerateTasks(threadId: thread.id, plan: plan)
        }
    }

    private func reschedulePreparationReminder(at index: Int, from previous: Date?) {
        let thread = threads[index]
        notifications.cancelPreparationReminder(threadId: thread.id)
        guard let departure = thread.scheduledDeparture, thread.state == .planned || thread.state == .ready
        else { return }
        Task { [notifications] in
            await notifications.schedulePreparationReminder(threadId: thread.id,
                                                            routeLabel: thread.routeLabel,
                                                            departure: departure)
        }
    }

    /// Why each thread's flight needs an ATC plan, and the threads whose filed plan has gone late, as the last
    /// regeneration found them. Not persisted: each comes from the route and the clock. (6.9.0)
    @Published private(set) var planNeeds: [UUID: FlightPlanNeed] = [:]
    @Published private(set) var lateFlightPlans: Set<UUID> = []

    /// Aerodromes on the route that OpenAIP flags as PPR. Falls back to the rows already on the
    /// thread when the airport layer is not loaded — an undownloaded dataset must never delete a
    /// requirement the pilot has already been shown, let alone one they have ticked.
    static func pprIdents(on plan: FlightPlan?, fallingBackTo existing: [ThreadTask]) -> [String] {
        let previous = existing.filter { $0.key == .pprObtained }.compactMap(\.subject)
        guard let plan else { return previous }
        let onRoute = Set(plan.waypoints.map(\.name).filter(looksLikeICAO))
        guard !onRoute.isEmpty else { return previous }
        // The PPR set, not the raw airport array: the array is released once the merge has read it.
        guard OpenAIPAirportDataService.shared.hasPPRData else { return previous }
        let ppr = OpenAIPAirportDataService.shared.pprIcaoCodes
        return onRoute.filter { ppr.contains($0.uppercased()) }.sorted()
    }

    /// Fuel grades the destination reports, so the fuel row can answer "can I fill up at the far
    /// end". Empty is "not stated", never "none available". From the kept fuel index, not the raw
    /// airport array: the array is released once the merge has read it. `aerodromes`: tests only.
    static func destinationFuels(on plan: FlightPlan?,
                                 aerodromes: OpenAIPAirportDataService? = nil) -> [String] {
        guard let plan,
              let arrival = plan.waypoints.map(\.name).last(where: looksLikeICAO)
        else { return [] }
        return (aerodromes ?? .shared).fuelTypes(forICAO: arrival).map(\.label)
    }

    // MARK: - Trips (v5.x)

    func trip(withId id: UUID) -> Trip? { trips.first { $0.id == id } }

    func trip(forThreadId id: UUID) -> Trip? {
        guard let tripId = thread(withId: id)?.tripId else { return nil }
        return trip(withId: tripId)
    }

    /// Legs of a trip, in flying order. Reads the order off the trip, which owns it.
    func legs(of trip: Trip) -> [FlightThread] {
        trip.legIds.compactMap { id in threads.first { $0.id == id } }
    }

    /// Make `threads` into one trip, moving their trip-scoped tasks up to it.
    ///
    /// The shared tasks are taken from the FIRST leg and stripped from every leg, so a tick made
    /// before the trip existed is carried up rather than lost — this is the path a standalone flight
    /// takes when a second leg is added to it, and its preparation should survive that.
    @discardableResult
    func formTrip(from threadIds: [UUID]) -> Trip? {
        // De-duplicate and keep only ids that actually resolve, in the order given. Without this a
        // repeated or unknown id still landed in `legIds`, producing a "trip" that is not
        // `isDegenerate` but has fewer real legs than it claims — the dangling state, at birth.
        var seen = Set<UUID>()
        let resolved = threadIds.filter { id in
            guard seen.insert(id).inserted else { return false }
            guard let index = threads.firstIndex(where: { $0.id == id }) else { return false }
            // A flight already under way, already closed out, or already in another trip is not
            // something to fold into a new one. (review F-formTrip)
            return threads[index].tripId == nil
                && threads[index].state != .flying
                && !threads[index].isFinished
        }
        guard resolved.count >= 2 else { return nil }
        let threadIds = resolved
        var trip = Trip(legIds: threadIds)
        // The one date in a trip the pilot actually chose: the first leg's departure. It is what an
        // undated later leg measures a shared tick against. (review F12)
        trip.scheduledStart = threads.first { $0.id == threadIds[0] }?.scheduledDeparture
        trip.sharedTasks = liftSharedTasks(from: threadIds, into: [])
        adopt(threadIds, into: trip.id)
        trips.append(trip)
        settleLegs(of: trip.id)
        saveThreads()
        saveTrips()
        return trip
    }

    /// Put a new flight into a trip straight after `anchorId`, forming the trip when the anchor is
    /// still alone. (v5.1)
    ///
    /// Unlike `formTrip`, the anchor may have flown already. That is the point: the next leg of a
    /// journey is often decided after the previous one landed (a stop the weather chose), and that
    /// flight is exactly the one a trip should keep together with what came before.
    ///
    /// `rebrief` is for a leg planned after a diversion: every shared briefing that can go stale
    /// (weather, NOTAM, DABS, GAFOR) comes back unticked for it, whatever the clock says. The
    /// six-hour rule assumes nothing changed, and a diversion is evidence that something did.
    @discardableResult
    func insertLeg(_ newThreadId: UUID, after anchorId: UUID, rebrief: Bool = false) -> Trip? {
        guard newThreadId != anchorId,
              let newIndex = threads.firstIndex(where: { $0.id == newThreadId }),
              threads[newIndex].tripId == nil,
              let anchorIndex = threads.firstIndex(where: { $0.id == anchorId })
        else { return nil }

        let tripIndex: Int
        if let tripId = threads[anchorIndex].tripId, let existing = trips.firstIndex(where: { $0.id == tripId }) {
            tripIndex = existing
            let position = (trips[tripIndex].legIds.firstIndex(of: anchorId) ?? trips[tripIndex].legIds.count - 1) + 1
            trips[tripIndex].legIds.insert(newThreadId, at: position)
            trips[tripIndex].sharedTasks = liftSharedTasks(from: [newThreadId],
                                                           into: trips[tripIndex].sharedTasks)
            adopt([newThreadId], into: tripId)
        } else {
            var trip = Trip(legIds: [anchorId, newThreadId])
            trip.scheduledStart = threads[anchorIndex].scheduledDeparture
            trip.sharedTasks = liftSharedTasks(from: [anchorId, newThreadId], into: [])
            adopt([anchorId, newThreadId], into: trip.id)
            trips.append(trip)
            tripIndex = trips.count - 1
        }

        if rebrief {
            for i in trips[tripIndex].sharedTasks.indices where trips[tripIndex].sharedTasks[i].key.goesStale {
                // `completedAt` is kept, so the row reads "checked 11:40, re-check for this leg" rather
                // than as something never done.
                trips[tripIndex].sharedTasks[i].state = .pending
                trips[tripIndex].sharedTasks[i].acknowledgedLegIds = []
            }
        }
        trips[tripIndex].touch()
        settleLegs(of: trips[tripIndex].id)
        saveThreads()
        saveTrips()
        return trips[tripIndex]
    }

    /// Trip-scoped rows of `threadIds` merged into `shared`: every leg's rows are candidates, and the
    /// most-settled version of each row wins.
    ///
    /// Taking leg 1 alone deleted whatever the other legs had recorded — and worse, a row leg 1 never
    /// needed (a France-only first leg emits no DABS) could not be produced by any later leg either,
    /// because `generate` filters trip-scoped specs off a leg. The row then existed nowhere on a trip
    /// that does enter Swiss airspace. (review F15)
    private func liftSharedTasks(from threadIds: [UUID], into shared: [ThreadTask]) -> [ThreadTask] {
        var promoted = Dictionary(shared.map { ($0.matchToken, $0) }, uniquingKeysWith: { first, _ in first })
        for id in threadIds {
            guard let index = threads.firstIndex(where: { $0.id == id }) else { continue }
            for task in threads[index].tasks where task.key.scope == .trip {
                if let existing = promoted[task.matchToken], existing.isSettled, !task.isSettled {
                    continue
                }
                promoted[task.matchToken] = task
            }
        }
        return promoted.values.sorted { $0.key.rawValue < $1.key.rawValue }
    }

    /// Mark threads as legs of `tripId`, their trip-scoped rows now living on the trip.
    private func adopt(_ threadIds: [UUID], into tripId: UUID) {
        for id in threadIds {
            guard let index = threads.firstIndex(where: { $0.id == id }) else { continue }
            threads[index].tripId = tripId
            threads[index].tasks.removeAll { $0.key.scope == .trip }
            threads[index].touch()
        }
    }

    /// The trip leg to fly next, once the leg before it has landed today. (v5.1)
    ///
    /// Only a trip's FIRST leg carries a firm departure (`FlightCreator` cannot know when the others
    /// land), so without this rule the next leg is never "today's flight": after landing at the stop,
    /// START FLIGHT started an unplanned flight, and the leg that had a route, a nav log and a fuel
    /// plan waiting flew without any of it.
    func nextTripLeg(now: Date = Date(), calendar: Calendar = .current) -> FlightThread? {
        for trip in trips {
            let legs = legs(of: trip)
            guard let next = legs.firstIndex(where: { $0.flightId == nil && !$0.isFinished && $0.state != .closeOut }),
                  next > 0 else { continue }
            let previous = legs[next - 1]
            guard previous.flightId != nil,
                  previous.state == .closeOut || previous.state == .done,
                  calendar.isDate(previous.updatedAt, inSameDayAs: now) else { continue }
            // Landed somewhere else: the next leg is only today's flight if it leaves from there (a
            // continuation). Offering LSMM → LSZS to an aircraft standing at LSPG would be the app
            // proposing a flight that cannot start.
            if let landed = previous.landedElsewhere,
               legs[next].routeLabel.components(separatedBy: " → ").first?.uppercased() != landed.landedIdent.uppercased() {
                continue
            }
            return legs[next]
        }
        return nil
    }

    /// The plan of the leg after the one flying `planId`, in its trip — what a change to one leg's
    /// timing or fuel has to be carried into. (v5.1)
    func nextLegPlanId(after planId: UUID) -> UUID? {
        guard let thread = threads.first(where: { $0.flightPlanId == planId }),
              let trip = trip(forThreadId: thread.id),
              let position = trip.legIds.firstIndex(of: thread.id),
              position + 1 < trip.legIds.count
        else { return nil }
        return self.thread(withId: trip.legIds[position + 1])?.flightPlanId
    }

    /// The leg after `threadId` in its trip, if any.
    func leg(after threadId: UUID) -> FlightThread? {
        guard let trip = trip(forThreadId: threadId),
              let position = trip.legIds.firstIndex(of: threadId),
              position + 1 < trip.legIds.count else { return nil }
        return thread(withId: trip.legIds[position + 1])
    }

    /// The flight ended somewhere other than planned. Call BEFORE `beginCloseOut`, so the open-flight-
    /// plan banner and the close reminder already name where the aircraft actually is — the aerodrome
    /// the pilot has to tell the FIC about. (v5.1)
    /// Where the flight landed, from its track: the thread's landing fee tasks become one per aerodrome. A task
    /// already answered for the same aerodrome keeps its state. (6.11.0)
    func recordLandedAerodromes(threadId: UUID, idents: [String], plan: FlightPlan?) {
        guard let index = threads.firstIndex(where: { $0.id == threadId }) else { return }
        let landed = idents.map { $0.uppercased() }
        guard threads[index].landedIdents != landed else { return }
        threads[index].landedIdents = landed
        threads[index].touch()
        saveThreads()
        regenerateTasks(threadId: threadId, plan: plan)
    }

    /// The flight's own mass and balance load, as its sheet has it now. (6.11.0)
    func setMassBalance(_ load: MassBalanceLoad, registration: String, threadId: UUID, now: Date = Date()) {
        guard let index = threads.firstIndex(where: { $0.id == threadId }) else { return }
        if let kept = threads[index].massBalance, kept.load == load,
           kept.registration.caseInsensitiveCompare(registration) == .orderedSame { return }
        threads[index].massBalance = ThreadMassBalance(registration: registration, load: load, updatedAt: now)
        threads[index].touch()
        saveThreads()
    }

    func recordLanding(threadId: UUID, plannedIdent: String, landedIdent: String, landedName: String) {
        guard let index = threads.firstIndex(where: { $0.id == threadId }),
              plannedIdent.uppercased() != landedIdent.uppercased() else { return }
        threads[index].landedElsewhere = LandedElsewhere(plannedIdent: plannedIdent, landedIdent: landedIdent,
                                                         landedName: landedName)
        // A PPR for the field not landed at doesn't apply any more: set aside, kept so the record shows it. A
        // tick stays a tick. (6.6.0, the author's t4 A)
        for i in threads[index].tasks.indices
        where threads[index].tasks[i].key == .pprObtained && threads[index].tasks[i].state == .pending
            && threads[index].tasks[i].subject?.uppercased() == plannedIdent.uppercased() {
            threads[index].tasks[i].state = .notApplicable
        }
        // The flight as flown: "LSZS → LSZE". A trip's label is built from its legs' labels, so this is
        // also what keeps "LSZS → LSZE → LSZQ" right once the continuation is added.
        let origin = threads[index].routeLabel.components(separatedBy: " → ").first ?? ""
        threads[index].routeLabel = origin.isEmpty ? landedIdent : "\(origin) → \(landedIdent)"
        // Said after END FLIGHT (`FlightCreator.landed`): the banner names the flight as flown.
        if openFlightPlanNotice?.threadId == threadId {
            openFlightPlanNotice = OpenFlightPlanNotice(threadId: threadId, routeLabel: threads[index].routeLabel)
        }
        threads[index].touch()
        saveThreads()
    }

    /// A stop flown past, or a landing taken as a stop skipped: what the close-out reminds the pilot of. Nil clears it
    /// (the skipped leg's plan cancelled). (6.6.0, t3 and t6)
    func recordSkippedStop(_ stop: SkippedStop?, threadId: UUID) {
        guard let index = threads.firstIndex(where: { $0.id == threadId }) else { return }
        threads[index].skippedStop = stop
        // The stop's PPR doesn't apply: the flight doesn't land there. A tick stays a tick.
        if let ident = stop?.ident.uppercased() {
            for i in threads[index].tasks.indices
            where threads[index].tasks[i].key == .pprObtained && threads[index].tasks[i].state == .pending
                && threads[index].tasks[i].subject?.uppercased() == ident {
                threads[index].tasks[i].state = .notApplicable
            }
        }
        threads[index].touch()
        saveThreads()
    }

    /// The continuation of a diversion was planned: the offer is answered.
    func markContinued(threadId: UUID) {
        guard let index = threads.firstIndex(where: { $0.id == threadId }),
              threads[index].landedElsewhere != nil else { return }
        threads[index].landedElsewhere?.continued = true
        threads[index].touch()
        saveThreads()
    }

    /// "Finish here": no continuation for this diversion.
    func dismissContinuation(threadId: UUID) {
        guard let index = threads.firstIndex(where: { $0.id == threadId }),
              threads[index].landedElsewhere != nil else { return }
        threads[index].landedElsewhere?.offerDismissed = true
        threads[index].touch()
        saveThreads()
    }

    /// Rename a flight after its route changed ends — a stop added, two legs joined.
    /// The pilot's name for a flight; empty goes back to its route label. (on-device review #4)
    func renameFlight(_ threadId: UUID, to name: String) {
        guard let index = threads.firstIndex(where: { $0.id == threadId }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let new: String? = trimmed.isEmpty ? nil : trimmed
        guard threads[index].name != new else { return }
        threads[index].name = new
        threads[index].touch()
        saveThreads()
    }

    /// The pilot's name for a trip; empty goes back to its aerodromes. (on-device review #4)
    func renameTrip(_ tripId: UUID, to name: String) {
        guard let index = trips.firstIndex(where: { $0.id == tripId }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let new: String? = trimmed.isEmpty ? nil : trimmed
        guard trips[index].name != new else { return }
        trips[index].name = new
        trips[index].updatedAt = Date()
        saveTrips()
    }

    func updateRouteLabel(_ label: String, threadId: UUID) {
        guard let index = threads.firstIndex(where: { $0.id == threadId }),
              threads[index].routeLabel != label else { return }
        threads[index].routeLabel = label
        threads[index].touch()
        saveThreads()
    }

    /// READY when everything before the flight is done, a leg's trip tasks included (`Trip.sharedTasks(for:in:)`). (6.5.0)
    private func settleReadiness(at index: Int) {
        let thread = threads[index]
        threads[index].settleReadiness(sharing: Trip.sharedTasks(for: thread, in: trips,
                                                                 departure: estimatedDepartures[thread.id]))
    }

    /// A later leg's estimated departure (its plan's, from the stop before), by thread, as the last regeneration read it:
    /// what its trip's NOTAMs and airspace are measured against. Not stored: every plan publish refreshes it. (6.6.0)
    private var estimatedDepartures: [UUID: Date] = [:]

    /// A trip measures an undated leg's shared ticks against its start, leg 1's departure: when leg 1 moves, the start
    /// moves with it. It kept the date the trip was formed with until 6.6.0 (the author's device check, v66-6).
    private func followTripStart(of thread: FlightThread) {
        guard let tripId = thread.tripId, let departure = thread.scheduledDeparture,
              let t = trips.firstIndex(where: { $0.id == tripId }), trips[t].legIds.first == thread.id,
              trips[t].scheduledStart != departure else { return }
        trips[t].scheduledStart = departure
        trips[t].touch()
        settleLegs(of: tripId)
        saveTrips()
    }

    /// Every leg of `tripId` settled again, after the trip's shared tasks changed: a leg whose own tasks are done is READY
    /// only once the trip's are too. The caller saves. (6.5.0)
    private func settleLegs(of tripId: UUID) {
        for index in threads.indices where threads[index].tripId == tripId {
            let before = threads[index].state
            settleReadiness(at: index)
            if threads[index].state != before { threads[index].touch() }
        }
    }

    /// Tick a shared task. Reached from whichever leg the pilot happens to be looking at — the state
    /// lives on the trip, so all of them see it at once.
    /// `fromLegId` is the leg the pilot was looking at when they ticked. A tick made there covers
    /// that leg outright — see `ThreadTask.acknowledgedLegIds` for why the timestamp alone could
    /// not. (review F13)
    func setSharedTaskState(_ state: ThreadTaskState, taskId: UUID, tripId: UUID, fromLegId: UUID? = nil) {
        guard let index = trips.firstIndex(where: { $0.id == tripId }),
              let taskIndex = trips[index].sharedTasks.firstIndex(where: { $0.id == taskId })
        else { return }
        trips[index].sharedTasks[taskIndex].state = state
        // Refreshing a stale briefing re-stamps it, which is what makes it cover the later legs.
        trips[index].sharedTasks[taskIndex].completedAt = (state == .done) ? Date() : nil
        if state == .done {
            if let fromLegId { trips[index].sharedTasks[taskIndex].acknowledgedLegIds.insert(fromLegId) }
        } else {
            // Un-ticking retracts the acknowledgement everywhere, or the row would stay green on
            // the leg it was ticked from while reading pending on every other leg.
            trips[index].sharedTasks[taskIndex].acknowledgedLegIds = []
        }
        trips[index].touch()
        settleLegs(of: tripId)
        saveThreads()
        saveTrips()
    }

    /// The weather block's one tick: "Weather briefed" and every country's area forecast at once, on the flight, or on its
    /// trip when it is a leg of one (where the briefing lives). A task marked not applicable stays so, unless the block
    /// itself is being marked not applicable, or the whole block was and is ticked again. One save. (6.5.0, the
    /// author's v65-1 and q4, 22 Oct 2026)
    func setWeatherState(_ state: ThreadTaskState, threadId: UUID) {
        func keeps(_ task: ThreadTask, of block: [ThreadTask]) -> Bool {
            task.state == .notApplicable && state != .notApplicable && !block.allSatisfy { $0.state == .notApplicable }
        }
        if let tripId = thread(withId: threadId)?.tripId, let index = trips.firstIndex(where: { $0.id == tripId }) {
            let block = trips[index].sharedTasks.filter { $0.key.isWeatherBlock }
            for i in trips[index].sharedTasks.indices where trips[index].sharedTasks[i].key.isWeatherBlock {
                if keeps(trips[index].sharedTasks[i], of: block) { continue }
                trips[index].sharedTasks[i].state = state
                trips[index].sharedTasks[i].completedAt = (state == .done) ? Date() : nil
                if state == .done {
                    trips[index].sharedTasks[i].acknowledgedLegIds.insert(threadId)
                } else {
                    trips[index].sharedTasks[i].acknowledgedLegIds = []
                }
            }
            trips[index].touch()
            settleLegs(of: tripId)
            saveThreads()
            saveTrips()
        } else if let index = threads.firstIndex(where: { $0.id == threadId }) {
            let block = threads[index].tasks.filter { $0.key.isWeatherBlock }
            for task in block {
                if keeps(task, of: block) { continue }
                threads[index].setState(state, forTaskWithId: task.id)
            }
            settleReadiness(at: index)
            saveThreads()
        }
    }

    /// A block's one tick (6.6.0, round 1 q4 A): every task in it, the leg's own and its trip's, as the weather block's
    /// tick does. A block of one task of the flight's own goes through `setTaskState`, so filing and closing the ATC
    /// flight plan keep what they set off (the close-out task, the reminder). A task marked not applicable stays so,
    /// unless the block itself is being marked not applicable, or the whole block was and is ticked again. One save.
    func setBlockState(_ state: ThreadTaskState, block: FlightBlock, threadId: UUID) {
        let own = block.tasks.filter { !block.sharedIds.contains($0.id) }
        let shared = block.tasks.filter { block.sharedIds.contains($0.id) }
        if shared.isEmpty, own.count == 1, let task = own.first {
            setTaskState(state, taskId: task.id, threadId: threadId)
            return
        }
        let allSetAside = block.tasks.allSatisfy { $0.state == .notApplicable }
        func keeps(_ task: ThreadTask) -> Bool {
            task.state == .notApplicable && state != .notApplicable && !allSetAside
        }
        let now = Date()
        if !shared.isEmpty, let tripId = thread(withId: threadId)?.tripId,
           let index = trips.firstIndex(where: { $0.id == tripId }) {
            for task in shared where !keeps(task) {
                guard let i = trips[index].sharedTasks.firstIndex(where: { $0.id == task.id }) else { continue }
                trips[index].sharedTasks[i].state = state
                trips[index].sharedTasks[i].completedAt = (state == .done) ? now : nil
                if state == .done {
                    trips[index].sharedTasks[i].acknowledgedLegIds.insert(threadId)
                } else {
                    trips[index].sharedTasks[i].acknowledgedLegIds = []
                }
            }
            trips[index].touch()
            saveTrips()
        }
        if let index = threads.firstIndex(where: { $0.id == threadId }) {
            for task in own where !keeps(task) {
                threads[index].setState(state, forTaskWithId: task.id, now: now)
            }
            settleReadiness(at: index)
        }
        if let tripId = thread(withId: threadId)?.tripId { settleLegs(of: tripId) }
        saveThreads()
    }

    /// Remove a leg, and dissolve the trip when it stops being one.
    ///
    /// A trip of one leg is just a flight, so the survivor gets its shared tasks back and becomes
    /// standalone again — otherwise its preparation would vanish with the container.
    func removeLeg(threadId: UUID) {
        guard let tripIndex = trips.firstIndex(where: { $0.legIds.contains(threadId) }) else {
            deleteThread(threadId: threadId)
            return
        }
        trips[tripIndex].legIds.removeAll { $0 == threadId }
        deleteThread(threadId: threadId)

        if trips[tripIndex].isDegenerate {
            let shared = trips[tripIndex].sharedTasks
            if let survivor = trips[tripIndex].legIds.first,
               let index = threads.firstIndex(where: { $0.id == survivor }) {
                threads[index].tripId = nil
                threads[index].tasks.append(contentsOf: shared)
                settleReadiness(at: index)
                threads[index].touch()
            }
            // Dissolved: recorded, so the other store's trips.json does not bring it back. (6.1)
            persistence.recordDeletion(.trip, id: trips[tripIndex].id, stamp: trips[tripIndex].updatedAt)
            trips.remove(at: tripIndex)
            saveThreads()
        } else {
            trips[tripIndex].touch()
        }
        saveTrips()
    }

    /// Serialises trip writes. `saveTripsOffMain` writes the WHOLE file from a detached task, and
    /// detached tasks have no ordering, so two quick ticks in the trip band could land out of order
    /// and leave the file holding the older array. Threads self-heal from that via their dirty-diff;
    /// trips have no such tracking, so a lost tick simply came back unticked. Chaining each write
    /// onto the previous one gives them the FIFO order the shape assumed. (review F-trips-order)
    ///
    /// Its first link is the launch load (set in `init`), so no write can reach the file before the
    /// load has read it.
    private var tripWriteChain: Task<Void, Never>?
    /// The last thread write asked for: each waits for the one before it. (6.1)
    private var threadWriteChain: Task<Void, Never>?

    private func saveTrips() {
        let previous = tripWriteChain
        tripWriteChain = Task {
            await previous?.value
            // The array as it is NOW, not when this was called. A trip formed during the launch load
            // snapshotted an array holding only itself, and writing that deleted every other trip:
            // for good if it landed before the load read the file, until the next save if after.
            // Reading here, behind the load, writes the merged array. A later link never reads less
            // than an earlier one did, so the file still only moves forward.
            await self.persistence.saveTripsOffMain(self.trips)
        }
    }

    /// Merge rather than assign, exactly as `loadThreadsAsync` does and for the same reason: this
    /// lands AFTER the iCloud-backed thread load, seconds into the session, and a trip the pilot
    /// formed in that window was overwritten out of memory while both its legs kept `tripId` — so
    /// `trip(forThreadId:)` found nothing (no trip band) and `context.isLeg` stayed true (the
    /// trip-scoped rows filtered off the legs). The preparation existed in neither place, and
    /// `saveTrips` then made the truncated file permanent. (review F10)
    ///
    /// A trip held in memory AND on disk keeps the copy edited last. At launch the two never meet
    /// (memory holds only trips formed during the load), but after "Sync to iCloud" moved the
    /// datastore, memory holds the old store's copy, and the new store may hold a newer one from
    /// another device: memory winning showed the stale copy, and the next `saveTrips` wrote it back
    /// over the newer one.
    ///
    /// For the same reason, a trip in memory that the new store's deletion records say was dissolved
    /// leaves memory (the loader has already left it out of the file's). (6.1)
    private func loadTrips() async {
        let loaded = await persistence.loadTripsOffMain()
        let ledger = await persistence.deletionLedgerOffMain(kinds: [.trip])
        let live = ledger.contains(.trip)
            ? trips.filter { !ledger.isDead(.trip, id: $0.id, stamp: $0.updatedAt) }
            : trips
        trips = Trip.merged(live, with: loaded)
        hasLoadedTrips = true
    }

    /// Trips that legs point at but that do not exist, rebuilt from those legs.
    ///
    /// A leg whose trip is missing was in neither list: the flights list shows a leg under its trip
    /// only (`tripId != nil`), and there was no trip. Its trip-scoped rows were not on it either,
    /// since they live on the trip. So the flight simply vanished, with its preparation (review F9).
    /// A trip can go missing when two devices write `trips.json` at once through iCloud Drive (the
    /// file holds every trip, the last writer wins), when the file does not decode, or when iCloud
    /// has evicted it. The legs, one file each, survive all three.
    ///
    /// The trip is rebuilt rather than its legs turned back into standalone flights, because the
    /// rebuild is what a surviving copy can still replace: its `updatedAt` is `Trip.rebuiltStamp`,
    /// older than any edit, so the real trip wins wherever it turns up (a later load, the switch's
    /// merge). Standalone legs would have had their `tripId` cleared for good.
    ///
    /// - Legs go in the order they were created, the only order a leg records (the real order lived
    ///   on the trip). A leg another trip lists stays with that trip.
    /// - The shared preparation is lost with the trip: its rows come back unticked, for each thing
    ///   any leg needs (a country's airspace activity on a route through it), plus any trip-scoped row a leg still
    ///   carries. The pilot re-ticks a weather briefing; nothing claims one was done.
    /// - Built in memory only. Nothing is written at load: it reaches `trips.json` with the next trip
    ///   save, so a load of an evicted file never writes over it.
    nonisolated static func rebuiltTrips(threads: [FlightThread], trips: [Trip]) -> [Trip] {
        let present = Set(trips.map(\.id))
        let listed = Set(trips.flatMap(\.legIds))
        var legsByTrip: [UUID: [FlightThread]] = [:]
        for thread in threads {
            guard let tripId = thread.tripId, !present.contains(tripId), !listed.contains(thread.id) else { continue }
            legsByTrip[tripId, default: []].append(thread)
        }
        return legsByTrip.map { tripId, legs in
            let ordered = legs.sorted { $0.createdAt < $1.createdAt }
            var trip = Trip(id: tripId, legIds: ordered.map(\.id))
            trip.createdAt = ordered.first?.createdAt ?? Trip.rebuiltStamp
            trip.updatedAt = Trip.rebuiltStamp
            trip.scheduledStart = ordered.first?.scheduledDeparture
            trip.sharedTasks = rebuiltSharedTasks(for: ordered)
            return trip
        }
        .sorted { $0.createdAt < $1.createdAt }
    }

    /// The trip-scoped rows a rebuilt trip needs: any a leg still carries (the most settled one per
    /// row), then every other row the legs' own shapes call for, unticked.
    private nonisolated static func rebuiltSharedTasks(for legs: [FlightThread]) -> [ThreadTask] {
        var shared: [String: ThreadTask] = [:]
        for leg in legs {
            for task in leg.tasks where task.key.scope == .trip {
                if let kept = shared[task.matchToken], kept.isSettled, !task.isSettled { continue }
                shared[task.matchToken] = task
            }
        }
        for leg in legs {
            var context = context(for: nil, profile: leg.profile,
                                  homeCountry: leg.homeCountry ?? deviceCountry(),
                                  countries: leg.countries ?? [])
            // At load, off the main actor: the copy the app shipped with. (6.5.0)
            context.registry = BriefingRegistryService.shipped
            for task in ThreadTaskEngine.generate(context: context) where task.key.scope == .trip {
                if shared[task.matchToken] == nil { shared[task.matchToken] = task }
            }
        }
        return shared.values.sorted { $0.key.rawValue < $1.key.rawValue }
    }

    // MARK: - Task mutation

    /// `now` is when a done task was done: the wall clock, but for the screenshots' scenes (their capture clock).
    func setTaskState(_ state: ThreadTaskState, taskId: UUID, threadId: UUID, now: Date = Date()) {
        guard let index = threads.firstIndex(where: { $0.id == threadId }) else { return }
        let wasOpen = threads[index].hasOpenFlightPlan
        threads[index].setState(state, forTaskWithId: taskId, now: now)
        settleReadiness(at: index)

        let task = threads[index].tasks.first { $0.id == taskId }

        // Filing a plan adds the close-out task that only makes sense once there is something to
        // close; un-filing removes it again.
        if task?.key == .flightPlanFiled {
            regenerateAfterFilingChange(at: index)
        }

        // Closing the plan retires the reminder and the banner.
        if threads[index].hasOpenFlightPlan == false && wasOpen {
            notifications.cancelFlightPlanCloseReminder(threadId: threadId)
            if openFlightPlanNotice?.threadId == threadId { openFlightPlanNotice = nil }
        }

        saveThreads()
    }

    /// Regenerate in place after the filed flag flipped, so the close-out task appears or disappears.
    private func regenerateAfterFilingChange(at index: Int) {
        var context = Self.context(for: nil, profile: threads[index].profile)
        context.flightPlanFiled = threads[index].flightPlanFiledAt != nil
        // A leg's trip-scoped rows live on the TRIP. `regenerateTasks` sets this and this path did
        // not, so `isLeg` defaulted to false and ticking "flight plan filed" on a leg re-created
        // weather/DABS/GAFOR/NOTAM/booking/debrief on it as pending duplicates of rows already
        // ticked in the trip band — dropping the leg from 6/6 to 6/11 and diverting START to the
        // outstanding-tasks prompt. (review F5)
        context.isLeg = threads[index].tripId != nil
        // Keep the route-derived parts of the existing tasks by regenerating from the tasks we have:
        // only the close-out task set depends on the filing flag, so a minimal context is enough to
        // decide it, and `generate` carries every other task's state across unchanged.
        let existing = threads[index].tasks
        context.hasRoute = existing.contains { $0.key == .routePlanned && $0.state == .done }
        let enriched = enrich(context, from: threads[index])
        threads[index].tasks = ThreadTaskEngine.generate(context: enriched, existing: existing)
        settleReadiness(at: index)
        threads[index].touch()
    }

    /// Rebuild the subject-bearing parts of a context (PPR aerodromes, fee aerodromes, countries)
    /// from tasks that already exist, so a regeneration triggered by something other than a plan edit
    /// does not drop them.
    private func enrich(_ context: ThreadTaskEngine.Context,
                        from thread: FlightThread) -> ThreadTaskEngine.Context {
        var result = context
        let tasks = thread.tasks
        // Both route-derived facts come from the thread's own record. Re-deriving either one here
        // would mean guessing, and the guess that used to live here was "Switzerland".
        if let home = thread.homeCountry, !home.isEmpty { result.homeCountry = home }
        result.pprIdents = tasks.filter { $0.key == .pprObtained }.compactMap(\.subject)
        result.feeIdents = tasks.filter { $0.key == .feesPaid }.compactMap(\.subject)
        // The thread's own record, never a reconstruction. The customs tasks name only FOREIGN
        // countries, so rebuilding the list from them required adding the home country back — and
        // with home hard-coded to CH that put Switzerland on every route in the world, which is
        // exactly how a Slovakia → Germany flight grew a DABS task and a "Swiss side" link.
        result.countries = thread.countries ?? []
        // The border block is the arrival's country: without it, ticking "flight plan filed" dropped the block. (6.6.0)
        result.arrivalCountry = thread.arrivalCountry
        // Keep the computed auto-task details rather than recomputing them from a context that no
        // longer has the plan.
        if let fuel = tasks.first(where: { $0.key == .fuelPlanned }), fuel.state == .done {
            result.fuelRequiredLitres = 1
            result.fuelOnBoardLitres = 1
        }
        if let weather = tasks.first(where: { $0.key == .weatherBriefed }) {
            result.weatherSummary = weather.detail
        }
        return result
    }

    // MARK: - Lifecycle

    /// Which followed flight, if any, the flight now starting is being flown for.
    ///
    /// Deliberately has NO "current thread" fallback, unlike `threadToCloseOut`. Attaching states a
    /// fact — and once stated, `threadToCloseOut`'s first branch trusts it absolutely, so a guess
    /// made here would be cemented rather than re-examined at the end. Only two signals are exact
    /// enough: the pilot pressed START FLIGHT inside a followed flight, or a plan is armed and one
    /// of them follows it. A flight with neither is left to resolve at the end, where the looser
    /// rule at least knows the flight actually happened.
    func threadToAttach(explicitThreadId: UUID?, planId: UUID?) -> UUID? {
        if let explicitThreadId,
           let explicit = thread(withId: explicitThreadId), !explicit.isFinished {
            return explicit.id
        }
        if let planId, let byPlan = thread(forPlanId: planId) { return byPlan.id }
        return nil
    }

    /// Link a followed flight to the flight that just started, and move it into FLY.
    func attachFlight(_ flightId: UUID, toThreadId threadId: UUID) {
        guard let index = threads.firstIndex(where: { $0.id == threadId }) else { return }
        // Finishing a thread is optional, so a thread that already flew and closed out is still
        // `!isFinished` and `thread(forPlanId:)` will hand it back when the pilot re-arms the same
        // saved route. Carrying the previous flight's filing latches into the new one made
        // `hasOpenFlightPlan` false for a plan that was genuinely open — no banner, no reminder,
        // on the second flight. A new flight is a new chapter. (review F4)
        if threads[index].state == .closeOut || threads[index].flightId != nil {
            threads[index].beginNewChapter()
        }
        threads[index].flightId = flightId
        threads[index].state = .flying
        threads[index].touch()
        notifications.cancelPreparationReminder(threadId: threadId)
        saveThreads()
    }

    /// Undo `attachFlight` for a flight the pilot abandoned.
    ///
    /// An abandoned flight did not happen, so the followed flight goes back to where it was: no
    /// flight id, and out of FLY. It returns to READY rather than PLANNED — the preparation was
    /// genuinely done, and making the pilot re-tick a briefing they really did perform would be the
    /// app lying in the other direction. (v5.x)
    func detachAbandonedFlight(_ flightId: UUID) {
        guard let index = threads.firstIndex(where: { $0.flightId == flightId && $0.state == .flying })
        else { return }
        threads[index].flightId = nil
        threads[index].state = .ready
        threads[index].touch()
        // The flight is off again, so the preparation nudge is due again if it has not passed.
        reschedulePreparationReminder(at: index, from: nil)
        saveThreads()
    }

    /// Move a thread into close-out when its flight ends. Returns the thread if it has work left.
    @discardableResult
    func beginCloseOut(threadId: UUID, flightId: UUID?) -> FlightThread? {
        guard let index = threads.firstIndex(where: { $0.id == threadId }) else { return nil }
        if let flightId { threads[index].flightId = flightId }
        threads[index].state = .closeOut
        threads[index].touch()

        // The banner and the reminder only exist when there is a filed plan still open — which is what
        // keeps a circuit session, or a flight that was never filed, completely quiet.
        if threads[index].hasOpenFlightPlan {
            openFlightPlanNotice = OpenFlightPlanNotice(threadId: threadId,
                                                        routeLabel: threads[index].routeLabel)
            scheduleCloseReminderIfNeeded(threadId: threadId)
        }
        saveThreads()
        return threads[index]
    }

    /// Which thread, if any, should go into close-out for a flight that just ended.
    ///
    /// Resolved from the flight and its plan rather than from a link made at flight start, so a flight
    /// launched from the widget or a deep link closes out its thread just like one started from Home.
    ///
    /// That last fallback is the loose one, and it has to be: a widget launch carries neither a thread
    /// nor a plan, so "the thread the pilot is currently following" is the only signal left. What it
    /// cannot see on its own is that the flight just flown was a DIFFERENT flight from the one in the
    /// list — and a circuit session is exactly that case, every time. Circuits are flown with no plan
    /// (`FlightLauncher` drops it), so without this guard a session of touch-and-gos would push a
    /// cross-country thread planned for Saturday into close-out, complete with its close-your-flight-
    /// plan banner for a flight that has not happened.
    ///
    /// A `.local` thread is still adopted: a planned circuit session IS this flight.
    func threadToCloseOut(flightId: UUID?, planId: UUID?,
                          isCircuitMode: Bool = false,
                          isUnplanned: Bool = false) -> UUID? {
        if let flightId, let byFlight = threads.first(where: { $0.flightId == flightId && !$0.isFinished }) {
            return byFlight.id
        }
        if let planId, let byPlan = thread(forPlanId: planId) { return byPlan.id }
        // "Fly without a plan" is the pilot stepping deliberately around a flight they had planned.
        // Adopting it here would close out the very flight they chose not to fly.
        if !isUnplanned,
           let current = currentThread, !current.isFinished, current.state != .closeOut,
           !(isCircuitMode && current.profile == .full),
           Self.isPlausiblyToday(current) {
            return current.id
        }
        return nil
    }

    /// Whether a thread could be the flight that was just flown, judged by its date alone.
    ///
    /// The fallback's whole problem is that it cannot see WHICH flight was flown, so the one thing
    /// it can still check is that the candidate is not scheduled for some other day. Without this a
    /// Thursday evening hop closed out Saturday's cross-country: the pilot got a close-your-flight-
    /// plan banner for a flight that had not happened, and — if they obeyed it — Saturday's real
    /// flight then reported `hasOpenFlightPlan == false` and raised no banner and no reminder at
    /// all. Guarding the circuits case alone was not enough, because Home offers no "not this one"
    /// button on a day with no hero flight. (review F2)
    ///
    /// A thread with NO scheduled departure stays eligible: that is the widget/deep-link case the
    /// fallback exists for, and it carries no date to contradict.
    static func isPlausiblyToday(_ thread: FlightThread, now: Date = Date()) -> Bool {
        guard let departure = thread.scheduledDeparture else { return true }
        return Calendar.current.isDate(departure, inSameDayAs: now)
    }

    /// The followed flight START FLIGHT should be about, if any.
    ///
    /// A flight already in FLY comes first — that is a session the pilot left and is coming back to,
    /// and offering to arm tomorrow's plan instead of resuming it is how the app ended up talking
    /// about the wrong flight entirely. Otherwise the one scheduled for today. (v5.x)
    var startableFlightToday: FlightThread? {
        if let flying = threads.first(where: { $0.state == .flying }) { return flying }
        // Landed at a stop: the next leg is what the pilot is here for, dated or not. (v5.1)
        if let next = nextTripLeg() { return next }
        let calendar = Calendar.current
        return threads
            .filter { !$0.isFinished && $0.state != .closeOut }
            .filter { thread in
                guard let departure = thread.scheduledDeparture else { return false }
                return calendar.isDateInToday(departure)
            }
            .min { ($0.scheduledDeparture ?? .distantFuture) < ($1.scheduledDeparture ?? .distantFuture) }
    }

    // MARK: - Circuits (v5.x)

    /// Offer to close out a circuit session that ran without a thread.
    ///
    /// Circuits are start-now-only by design — there is no way to plan one, so a session of
    /// touch-and-gos reaches END FLIGHT with nothing to resolve and used to get no close-out at all:
    /// no logbook line, no debrief. That is exactly the `.local` profile's job.
    ///
    /// An OFFER rather than a thread created behind the pilot's back. A thread is optional
    /// throughout, and putting unearned admin in front of a student who just flew six circuits is
    /// what that rule exists to prevent. Silence is dismissible; a spawned thread is a chore.
    func offerCircuitCloseOut(flightId: UUID, departureIdent: String?, aircraftRegistration: String?) {
        let ident = departureIdent?.trimmingCharacters(in: .whitespaces).uppercased()
        circuitCloseOutOffer = CircuitCloseOutOffer(
            flightId: flightId,
            routeLabel: (ident?.isEmpty == false)
                ? L10n.Flights.circuitsAt(ident!)
                : L10n.Button.circuits,
            aircraftRegistration: aircraftRegistration
        )
    }

    /// Accept the offer: a `.local` thread already in close-out, holding the session's own tasks.
    @discardableResult
    func acceptCircuitCloseOut(_ offer: CircuitCloseOutOffer) -> FlightThread {
        let thread = createThread(from: nil,
                                  profile: .local,
                                  routeLabel: offer.routeLabel,
                                  aircraftRegistration: offer.aircraftRegistration)
        circuitCloseOutOffer = nil
        // Straight to CLOSE: the flying already happened, so PLAN and PREPARE have nothing to ask.
        beginCloseOut(threadId: thread.id, flightId: offer.flightId)
        return thread
    }

    /// Arm the one reminder that matters. Safe to call more than once — scheduling replaces by
    /// identifier, so repeated full-stops in a circuit session just move it.
    ///
    /// `delay` distinguishes the two arming points. END FLIGHT uses the short one: the pilot has the
    /// app open and the in-app banner is already up. A confirmed full-stop landing uses the long
    /// one, and is the case that actually needs a notification — the pilot who lands, shuts down and
    /// walks away without pressing anything used to get NO prompt at all before search and rescue
    /// was alerted (Skyguide's RCC at ETA+30 in Switzerland), because this was only ever called from `beginCloseOut` despite the comment
    /// here claiming the detector called it. (review F6)
    func scheduleCloseReminderIfNeeded(threadId: UUID,
                                       delay: TimeInterval = NotificationService.postFlightDelay) {
        guard let thread = thread(withId: threadId), thread.hasOpenFlightPlan else { return }
        let rule = closeOut(for: thread).rule
        Task { [notifications] in
            await notifications.scheduleFlightPlanCloseReminder(threadId: thread.id,
                                                               routeLabel: thread.routeLabel,
                                                               rule: rule,
                                                               delay: delay)
        }
    }

    /// How this flight's plan is closed: by the rule of the country it landed in, the diversion's after a
    /// diversion. `aerodromeHasTower` answers for a country where only a controlled aerodrome closes it. (6.5.0)
    func closeOut(for thread: FlightThread, aerodromeHasTower: ((String) -> Bool?)? = nil) -> CloseOut {
        Self.closeOut(for: thread, registry: BriefingRegistryService.shared.registry, aerodromeHasTower: aerodromeHasTower)
    }

    nonisolated static func closeOut(for thread: FlightThread, registry: BriefingRegistry?,
                                     aerodromeHasTower: ((String) -> Bool?)? = nil) -> CloseOut {
        let aerodrome = thread.landedElsewhere?.landedIdent ?? thread.arrivalIdent ?? arrival(inLabel: thread.routeLabel)
        // A field landed at that no ICAO prefix places (a private strip): the planned destination's country, the
        // likeliest; a thread from before 6.5.0 has none recorded until its next regeneration.
        let country = aerodrome.flatMap { ICAOCountry.country(of: $0) } ?? thread.arrivalCountry
        return CloseOut.make(registry: registry, country: country, aerodrome: aerodrome,
                             aerodromeHasTower: aerodrome.flatMap { aerodromeHasTower?($0) ?? nil })
    }

    /// "LSZQ" from the label "LSGS → LSZQ" (`routeLabel(for:)`), for a thread written before `arrivalIdent`.
    nonisolated static func arrival(inLabel label: String) -> String? {
        guard let last = label.components(separatedBy: " → ").dropFirst().last?.trimmingCharacters(in: .whitespaces),
              looksLikeICAO(last) else { return nil }
        return last
    }

    /// A full-stop landing was confirmed for the running flight: arm the close reminder on whatever
    /// thread that flight belongs to, without waiting for END FLIGHT.
    ///
    /// Resolution is deliberately narrower than `threadToCloseOut`'s: only an EXACT `flightId`
    /// match, never the `currentThread` fallback. Arming a reminder is cheap to get right and
    /// expensive to get wrong, and this fires automatically with nothing the pilot can see or
    /// correct — so it must not guess. (review F6)
    func noteFullStopLanding(flightId: UUID) {
        guard let thread = threads.first(where: { $0.flightId == flightId && !$0.isFinished }) else { return }
        // Half the alerting delay of the country landed in, 15 min where none is published. (6.5.0)
        scheduleCloseReminderIfNeeded(threadId: thread.id, delay: closeOut(for: thread).reminderDelay)
    }

    /// A close requested before the threads finished loading, replayed once they have.
    ///
    /// The notification action can arrive at cold launch, while `loadThreadsAsync` is still reading
    /// an iCloud-backed directory. Returning silently from an empty array meant the pilot confirmed
    /// the plan was closed and the app kept the thread open, then re-raised the banner. (review F17)
    private var deferredCloseRequests: Set<UUID> = []

    /// Mark the flight plan closed — from the banner, the task row, or the notification action.
    func markFlightPlanClosed(threadId: UUID) {
        guard let index = threads.firstIndex(where: { $0.id == threadId }) else {
            if !hasLoadedThreads { deferredCloseRequests.insert(threadId) }
            return
        }
        threads[index].flightPlanClosedAt = Date()
        if let task = threads[index].tasks.first(where: { $0.key == .flightPlanClosed }) {
            threads[index].setState(.done, forTaskWithId: task.id)
        }
        threads[index].touch()
        notifications.cancelFlightPlanCloseReminder(threadId: threadId)
        if openFlightPlanNotice?.threadId == threadId { openFlightPlanNotice = nil }
        saveThreads()
    }

    /// Finish a thread. Anything still pending stays pending — the thread simply stops asking.
    func finishThread(threadId: UUID) {
        guard let index = threads.firstIndex(where: { $0.id == threadId }) else { return }
        threads[index].state = .done
        threads[index].touch()
        notifications.cancelAll(threadId: threadId)
        if currentThreadId == threadId {
            currentThreadId = nil
            saveCurrentThreadPointer()
        }
        if openFlightPlanNotice?.threadId == threadId { openFlightPlanNotice = nil }
        saveThreads()
    }

    func deleteThread(threadId: UUID) {
        guard let index = threads.firstIndex(where: { $0.id == threadId }) else { return }
        let thread = threads[index]
        // Backstop for any caller that is not `removeLeg`: never leave a trip holding an id whose
        // thread no longer exists. `removeLeg` has already done this (and handles dissolving the
        // trip properly); this only catches a leg deleted by some other path. (review F14)
        for tripIndex in trips.indices where trips[tripIndex].legIds.contains(threadId) {
            trips[tripIndex].legIds.removeAll { $0 == threadId }
            trips[tripIndex].touch()
            saveTrips()
        }
        threads.remove(at: index)
        lastPersisted[threadId] = nil
        deletedThreadIds.insert(threadId)
        // Recorded before the file goes, so the other store's copy stays deleted too. (6.1)
        persistence.recordDeletion(.thread, id: threadId, stamp: thread.updatedAt)
        persistence.deleteFlightThread(thread)
        notifications.cancelAll(threadId: threadId)
        if currentThreadId == threadId {
            currentThreadId = nil
            saveCurrentThreadPointer()
        }
        if openFlightPlanNotice?.threadId == threadId { openFlightPlanNotice = nil }
    }

    /// The plan a cancelled flight takes with it: the copy of the route made for the flight
    /// (`flightOwned`, R1), which nothing else can reach once the flight is gone. Never a route from
    /// the library, and never a copy another flight or a logbook entry still points at (the logbook
    /// exports it with the flight). Deleting the flight used to leave every such copy behind, hidden
    /// from Routes for good. (v6.0 review)
    nonisolated static func planToDelete(withThread threadId: UUID, threads: [FlightThread],
                                         plans: [FlightPlan], logbookPlanIds: Set<UUID>) -> FlightPlan? {
        guard let planId = threads.first(where: { $0.id == threadId })?.flightPlanId,
              let plan = plans.first(where: { $0.id == planId }), plan.flightOwned == true,
              !threads.contains(where: { $0.id != threadId && $0.flightPlanId == planId }),
              !logbookPlanIds.contains(planId)
        else { return nil }
        return plan
    }

    // MARK: - Cancelling a trip (6.1)

    /// Whether a leg is in the air: its page is in FLY, or its plan is the plan of the flight under
    /// way (`flyingPlanId`) even though its page never heard of that flight. Deleting that plan would
    /// take the route off the map in flight.
    nonisolated static func isFlying(_ leg: FlightThread, flyingPlanId: UUID? = nil) -> Bool {
        if leg.state == .flying { return true }
        guard let flyingPlanId else { return false }
        return leg.flightPlanId == flyingPlanId
    }

    /// Whether a leg has flown, or is flying.
    ///
    /// Flown means a flight is attached to it (`flightId`, set at START FLIGHT and kept through
    /// close-out), or its page is past READY (FLY, CLOSE, finished). Its flight is in the logbook or on
    /// its way there, and its page still carries the close-out: the flight plan to close, the logbook
    /// line. Until 6.6.0 only a leg still PLANNED or READY, with no flight, was one "Cancel trip" took.
    nonisolated static func isFlownOrFlying(_ leg: FlightThread, flyingPlanId: UUID? = nil) -> Bool {
        if leg.flightId != nil || isFlying(leg, flyingPlanId: flyingPlanId) { return true }
        switch leg.state {
        case .planned, .ready: return false
        case .flying, .closeOut, .done: return true
        }
    }

    /// Whether "Cancel trip" leaves a leg alone: it is flying, or it has flown and its ATC flight plan is still open,
    /// which keeps its page, and the plan's close-out, until the plan is closed. A leg that flew otherwise goes with
    /// the others, its flight staying in the logbook (the author's C A, 24 Oct 2026). (6.6.0)
    nonisolated static func staysOnCancel(_ leg: FlightThread, flyingPlanId: UUID? = nil) -> Bool {
        isFlying(leg, flyingPlanId: flyingPlanId)
            || (isFlownOrFlying(leg, flyingPlanId: flyingPlanId) && leg.hasOpenFlightPlan)
    }

    /// The legs "Cancel trip" removes, in flying order: every leg but those `staysOnCancel` keeps. Until 6.6.0 the
    /// legs not flown yet only, so after a leg had flown the trip went one leg at a time (v66-9).
    nonisolated static func legsToCancel(in trip: Trip, threads: [FlightThread],
                                         flyingPlanId: UUID? = nil) -> [FlightThread] {
        trip.legIds
            .compactMap { id in threads.first { $0.id == id } }
            .filter { !staysOnCancel($0, flyingPlanId: flyingPlanId) }
    }

    /// Whether a trip offers "Cancel trip": a leg is left to cancel, none of its legs is in the air, and one is not
    /// finished yet (a trip flown to its end is the logbook's record, not a plan to cancel). A trip is changed on the
    /// ground: in flight the action is not offered at all, and the trip can be cancelled once the leg has landed.
    /// (6.1; 6.6.0: from any leg)
    nonisolated static func canCancel(_ trip: Trip, threads: [FlightThread], flyingPlanId: UUID? = nil) -> Bool {
        let legs = trip.legIds.compactMap { id in threads.first { $0.id == id } }
        guard !legs.contains(where: { isFlying($0, flyingPlanId: flyingPlanId) }),
              legs.contains(where: { !$0.isFinished }) else { return false }
        return !legsToCancel(in: trip, threads: threads, flyingPlanId: flyingPlanId).isEmpty
    }

    func setCurrentThread(_ threadId: UUID?) {
        currentThreadId = threadId
        saveCurrentThreadPointer()
    }

    /// A thread whose flight plan was filed and never closed after landing.
    struct OpenFlightPlanNotice: Equatable {
        let threadId: UUID
        let routeLabel: String
    }

    /// A circuit session that ended without a thread, and the offer to close it out. (v5.x)
    struct CircuitCloseOutOffer: Equatable {
        let flightId: UUID
        let routeLabel: String
        let aircraftRegistration: String?
    }

    // MARK: - Context building

    /// Build the engine context from a plan, resolving the countries the route crosses.
    ///
    /// Main-actor because the border test reads `CountryBoundaries.shared`; the pure work lives in the
    /// `countries:` overload below so tests (and any off-main caller) can drive it directly.
    @MainActor
    static func context(for plan: FlightPlan?,
                        profile: ThreadProfile,
                        homeCountry: String? = nil) -> ThreadTaskEngine.Context {
        let crossed: [String] = plan.map { plan in
            RouteDataCalculator.countries(crossing: plan.waypoints.map {
                CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
            })
        } ?? []
        let departure = departureCountry(of: plan)
        let arrival = arrivalCountry(of: plan)
        var built = context(for: plan,
                            profile: profile,
                            homeCountry: homeCountry ?? departure ?? deviceCountry(),
                            countries: ordered(crossed, departure: departure, arrival: arrival))
        built.departureCountry = departure
        built.arrivalCountry = arrival
        built.registry = BriefingRegistryService.shared.registry
        built.borders = BorderDataService.shared.registry
        if let plan, let rules = built.registry?.flightPlan {
            built.planNeed = rules.need(for: flightPlanFlight(plan, departure: departure, arrival: arrival))
        }
        return built
    }

    /// A route as the flight plan rules read it: the states under it, in order, at their real borders (no margin:
    /// LSZQ → LFGA crosses France's, a circuit at LSZQ doesn't), its ends, and whether its times fall at night. (6.9.0)
    static func flightPlanFlight(_ plan: FlightPlan, departure: String?, arrival: String?) -> FlightPlanRules.Flight {
        let points = plan.waypoints.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
        var states: [String] = departure.map { [$0] } ?? []
        for point in RouteDataCalculator.sampledPoints(for: points) {
            let here = CountryBoundaries.shared.countries(near: point, bufferNm: 0)
            guard let state = here.contains(states.last ?? "") ? nil : here.sorted().first else { continue }
            states.append(state)
        }
        if let arrival, states.last != arrival { states.append(arrival) }
        let idents = plan.waypoints.map { $0.name.trimmingCharacters(in: .whitespaces).uppercased() }
        let night = CivilTwilight.flightIsNight(departure: plan.plannedDepartureTime,
                                                arrival: plan.plannedDepartureTime?.addingTimeInterval(plan.totalEET),
                                                from: points.first, to: points.last)
        return FlightPlanRules.Flight(states: states, departure: idents.first, arrival: idents.last, isNight: night)
    }

    /// The time a late plan turns red: 30 minutes after the filed time, the strictest limit found, or the country's
    /// own where shorter (f7 A). Nil with no planned time.
    nonisolated static func flightPlanLateAt(plan: FlightPlan?, rules: FlightPlanRules?, departureCountry: String?) -> Date? {
        guard let planned = plan?.plannedDepartureTime else { return nil }
        let ident = plan?.waypoints.first?.name.trimmingCharacters(in: .whitespaces).uppercased()
        let state = rules?.departureState(aerodrome: ident, country: departureCountry)
        let minutes = min(30, rules?.rule(for: state)?.cancelAfterMinutes ?? 30)
        return planned.addingTimeInterval(TimeInterval(minutes * 60))
    }

    /// The country you are departing FROM, which is what decides which of the crossed countries are
    /// foreign. Hard-coding this to CH meant a Slovak pilot leaving Slovakia was told to clear
    /// customs into their own country, and that Switzerland was somehow involved.
    static func departureCountry(of plan: FlightPlan?) -> String? {
        guard let first = plan?.waypoints.first else { return nil }
        return aerodromeCountry(ident: first.name, latitude: first.latitude, longitude: first.longitude)
    }

    /// The country the route ends in: where the flight plan is closed, by that country's rule. (6.5.0)
    static func arrivalCountry(of plan: FlightPlan?) -> String? {
        guard let waypoints = plan?.waypoints, waypoints.count >= 2, let last = waypoints.last else { return nil }
        return aerodromeCountry(ident: last.name, latitude: last.latitude, longitude: last.longitude)
    }

    /// The country an aerodrome is in: its ICAO code's (`ICAOCountry`), else the boundary polygon it lies in when
    /// only one holds it, else the nearest country as the route's crossing test finds it. The route's own list was
    /// the answer until 6.5.0: alphabetical and widened by 10 NM, it gave Basel-Mulhouse to Switzerland.
    static func aerodromeCountry(ident: String?, latitude: Double, longitude: Double) -> String? {
        if let country = ICAOCountry.country(of: ident) { return country }
        let at = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        let inside = CountryBoundaries.shared.countries(near: at, bufferNm: 0)
        if inside.count == 1 { return inside.first }
        return RouteDataCalculator.countries(crossing: [at]).first
    }

    /// The route's countries with the departure's first and the arrival's in: the crossing test samples every
    /// 10 NM with a 10 NM margin and returns them sorted, so an aerodrome's own country could be missing from it
    /// or come after its neighbour's.
    nonisolated static func ordered(_ crossed: [String], departure: String?, arrival: String?) -> [String] {
        var countries = crossed
        for country in [arrival, departure].compactMap({ $0 }) where !countries.contains(country) {
            countries.append(country)
        }
        let rest = countries.filter { $0 != departure }.sorted()
        return (departure.map { [$0] } ?? []) + rest
    }

    /// Last resort for a thread with no route at all — circuits with no plan, typically flown at
    /// home. The device's own region is a far better guess than a constant, and it is the same
    /// signal onboarding already uses to propose which data to download.
    nonisolated static func deviceCountry() -> String {
        Locale.current.region?.identifier ?? ""
    }

    /// Pure context builder. `countries` is supplied by the caller because deciding which countries a
    /// route crosses needs the main actor, and everything else here does not.
    nonisolated static func context(for plan: FlightPlan?,
                                    profile: ThreadProfile,
                                    homeCountry: String = "CH",
                                    countries: [String]) -> ThreadTaskEngine.Context {
        var context = ThreadTaskEngine.Context(profile: profile, homeCountry: homeCountry)
        guard let plan, !plan.waypoints.isEmpty else {
            // No route at all — a circuit session, flown at home by definition. Assuming the home
            // country here is reasonable; assuming it for a route we simply failed to measure is not,
            // which is why the two cases are separated.
            context.countries = countries.isEmpty ? [homeCountry].filter({ !$0.isEmpty }) : countries
            return context
        }

        context.hasRoute = plan.waypoints.count >= 2
        let idents = plan.waypoints.map(\.name).map { $0.trimmingCharacters(in: .whitespaces) }
        context.onlyCircuits = idents.count >= 2 && Set(idents.map { $0.uppercased() }).count == 1
        context.departureIdent = idents.first
        context.arrivalIdent = idents.last

        // Only landings AWAY from the departure field can attract a fee. Waypoint names are free
        // text (they can be "JORAT VOR"), so restrict this to things shaped like an ICAO ident.
        // Landed elsewhere (the diversion END FLIGHT settled): the fee is the field landed at's, with its tariff and its
        // chart; the route itself is never rewritten by a diversion. (6.6.0, the author's t4 A)
        let landedAt = plan.diversion?.landedAt != nil
            ? plan.diversion?.ident.trimmingCharacters(in: .whitespaces).uppercased() : nil
        if let arrival = landedAt ?? context.arrivalIdent,
           arrival != context.departureIdent,
           Self.looksLikeICAO(arrival) {
            context.feeIdents = [arrival]
        }

        // A route we could not resolve to any country is UNKNOWN, not "at home". Substituting the
        // home country here is what put Swiss products on flights that never approach Switzerland;
        // an empty list simply produces no country-specific tasks, which is the honest outcome.
        context.countries = countries

        // A plan with no fuel figures entered leaves the fuel task pending rather than claiming a
        // zero-litre flight is adequately fuelled.
        context.fuelRequiredLitres = plan.fuelRequired ?? 0
        context.fuelOnBoardLitres = plan.fuelOnBoard ?? 0
        return context
    }

    /// Four letters, all uppercase — good enough to tell "LSGY" from "JORAT VOR" without an airport
    /// lookup, and a wrong guess only costs a task the pilot can dismiss.
    nonisolated static func looksLikeICAO(_ value: String) -> Bool {
        value.count == 4 && value.allSatisfy { $0.isLetter && $0.isUppercase }
    }

    nonisolated static func routeLabel(for plan: FlightPlan?) -> String {
        guard let plan else { return L10n.Thread.untitledFlight }
        let names = plan.waypoints.map(\.name).filter { !$0.isEmpty }
        if names.count >= 2, let first = names.first, let last = names.last { return "\(first) → \(last)" }
        return plan.name.isEmpty ? (names.first ?? L10n.Thread.untitledFlight) : plan.name
    }

    // MARK: - Persistence

    /// Persist only the threads that changed, off the main actor — same dirty-diff shape the plan
    /// manager uses, for the same reason (this is called on every task tick).
    /// Threads deleted while a save was in flight.
    ///
    /// `deleteThread` removes the file synchronously on the main actor while `saveThreads` writes
    /// from a detached utility task. Tick a task and then delete that flight in the next touch
    /// event, and the late write could re-create the file — resurrecting a thread the pilot
    /// deleted, with `lastPersisted` already cleared so nothing ever noticed. (review, concurrency)
    private var deletedThreadIds: Set<UUID> = []

    private func saveThreads() {
        let changed = threads.filter { lastPersisted[$0.id] != $0 }
        guard !changed.isEmpty else { return }
        // In the order they were asked for, like the trips: a leg created and put into its trip in
        // the same breath was saved twice at once, and when the first write landed last the leg's
        // file lost its trip id, so after a relaunch the leg showed on its own beside its trip. (6.1)
        let previous = threadWriteChain
        threadWriteChain = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            // Re-read on the main actor AFTER the hop: anything deleted in the meantime is dropped.
            let live = changed.filter { !self.deletedThreadIds.contains($0.id) }
            guard !live.isEmpty else { return }
            let written = await self.persistence.saveFlightThreadsOffMain(changed: live)
            let confirmed = Set(written)
            for thread in live where confirmed.contains(thread.id) && !self.deletedThreadIds.contains(thread.id) {
                self.lastPersisted[thread.id] = thread
            }
        }
    }

    private func loadThreadsAsync() async {
        let loaded = await persistence.loadFlightThreadsOffMain()
        let ledger = await persistence.deletionLedgerOffMain(kinds: [.thread])
        let (memory, stampedFlown) = liveThreads(given: ledger)
        threads = Self.mergedThreads(memory: memory, loaded: loaded)
        // What this store holds on disk, whichever copy memory kept. After a move that is the new
        // store's copy: a newer one kept in memory then differs from it, so the next save writes
        // it into the store it now belongs to. (A load itself writes nothing.)
        for thread in loaded {
            lastPersisted[thread.id] = thread
        }
        // A pointer to a thread that no longer exists would leave Home advertising nothing.
        if let current = currentThreadId, !threads.contains(where: { $0.id == current }) {
            currentThreadId = nil
            saveCurrentThreadPointer()
        }
        // Every caller has loaded the trips first, so a leg whose trip is still missing now points
        // at one that does not exist here. Before `hasLoadedThreads`, so no list shows it vanished.
        let rebuilt = Self.rebuiltTrips(threads: threads, trips: trips)
        if !rebuilt.isEmpty {
            AppLog.general.debugLine("Rebuilt \(rebuilt.count) trip(s) that their legs point at")
            trips += rebuilt
        }
        hasLoadedThreads = true
        if stampedFlown { saveThreads() }
        // Replay anything the pilot confirmed while this load was still in flight.
        let deferred = deferredCloseRequests
        deferredCloseRequests = []
        for threadId in deferred { markFlightPlanClosed(threadId: threadId) }
    }

    /// The pages in memory without those the store's deletion records say are dead (deleted, and
    /// not edited since). After "Sync to iCloud" moved the datastore, memory holds the old store's
    /// pages: one deleted in the new store stayed on screen, and its next edit wrote it back. A page
    /// leaving memory takes its `lastPersisted` and its reminders with it.
    ///
    /// A page being flown stays, stamped as an edit later than the deletion: the flight in progress is
    /// this device's, and the page carries its close-out. Returns whether one was stamped (it is then
    /// saved). (6.1)
    private func liveThreads(given ledger: DeletionLedger) -> (threads: [FlightThread], stampedFlown: Bool) {
        guard ledger.contains(.thread) else { return (threads, false) }
        var live: [FlightThread] = []
        var stamped = false
        for var thread in threads {
            guard ledger.isDead(.thread, id: thread.id, stamp: thread.updatedAt) else {
                live.append(thread)
                continue
            }
            if thread.state == .flying {
                thread.updatedAt = DeletionRecords.stamp(after: ledger.mark(.thread, id: thread.id)?.deletedAt)
                live.append(thread)
                stamped = true
            } else {
                lastPersisted[thread.id] = nil
                notifications.cancelAll(threadId: thread.id)
                if openFlightPlanNotice?.threadId == thread.id { openFlightPlanNotice = nil }
            }
        }
        let dropped = threads.count - live.count
        if dropped > 0 {
            AppLog.general.publicLine("Dropped \(dropped) flight page(s) deleted in this store")
        }
        return (live, stamped)
    }

    /// The threads after a load: those in memory and those the store holds, one per id. For a page
    /// in both, the copy edited last (`updatedAt`, which every edit stamps) wins; a tie keeps memory's.
    ///
    /// Memory used to win outright. At launch that is harmless (memory holds only the pages created
    /// while the load ran), but after "Sync to iCloud" moved the datastore, memory holds the old
    /// store's copy and the new store may hold a newer one, edited on another device: the stale copy
    /// stayed on screen, and the next edit of that page wrote it back over the newer one.
    ///
    /// One exception: a page being flown keeps memory's copy. The flight in progress is this
    /// device's, and a copy from the other store (one that never saw the flight start) would take
    /// its flight id off it, and with it the close-out at END FLIGHT.
    ///
    /// Nothing is dropped here. The deletion records (6.1) take the dead pages out of both sides
    /// before they meet: the loader leaves out the store's dead files, and `liveThreads(given:)` the
    /// dead pages in memory.
    nonisolated static func mergedThreads(memory: [FlightThread], loaded: [FlightThread]) -> [FlightThread] {
        var byId: [UUID: FlightThread] = [:]
        for thread in memory where byId[thread.id] == nil {
            byId[thread.id] = thread
        }
        for thread in loaded {
            guard let kept = byId[thread.id] else {
                byId[thread.id] = thread
                continue
            }
            if kept.state != .flying, thread.updatedAt > kept.updatedAt {
                byId[thread.id] = thread
            }
        }
        return byId.values.sorted {
            $0.createdAt != $1.createdAt ? $0.createdAt > $1.createdAt : $0.id.uuidString < $1.id.uuidString
        }
    }

    private func saveCurrentThreadPointer() {
        if let id = currentThreadId {
            defaults.set(id.uuidString, forKey: currentThreadKey)
        } else {
            defaults.removeObject(forKey: currentThreadKey)
        }
    }

    private func loadCurrentThreadPointer() {
        guard let raw = defaults.string(forKey: currentThreadKey) else { return }
        currentThreadId = UUID(uuidString: raw)
    }
}

// MARK: - Starting from a flight's page (6.2.0)

/// What FLY's card on a flight's page offers: START FLIGHT (CIRCUITS for a local flight) on its day,
/// "Start now" behind a question on another day, and, while another flight is running, why it can't
/// start.
///
/// A flight in progress was not part of the rule. Opened from its "Flight tomorrow" reminder during
/// another flight, the page offered "Start now", asked its question, and then the launcher refused
/// without a word: the pilot was back on the running flight's Cockpit with no idea why (device check,
/// 10 Oct). Ending that flight from here is not the answer either: END FLIGHT has its own sequence in
/// the Cockpit (the track times, the logbook line, the ATC flight plan to close), never run from a
/// notification's page. So the page says what is going on, where the button was. (6.2.0)
enum ThreadStartOffer: Equatable {
    /// Nothing to start: this page's flight has flown or is the one flying, or whoever presents the
    /// page can't start a flight.
    case none
    /// START FLIGHT, or CIRCUITS: the flight is due.
    case start
    /// "Start now", then a question: the flight is planned for another day.
    case startEarly
    /// Another flight is running, flown in the aircraft named (nil when it has no registration).
    case flightInProgress(registration: String?)

    /// - Parameters:
    ///   - canStart: the page's presenter can start a flight (`FlightThreadView.onStartFlight`).
    ///   - isDue: the flight is today's, undated, or the next leg from a stop.
    ///   - isFlightActive: a flight is running (`AppState.isFlightActive`).
    ///   - runningFlight: that flight, when there is one.
    static func make(for thread: FlightThread, canStart: Bool, isDue: Bool,
                     isFlightActive: Bool, runningFlight: Flight?) -> ThreadStartOffer {
        guard canStart, thread.flightId == nil else { return .none }
        guard isFlightActive else { return isDue ? .start : .startEarly }
        // The running flight's own page, which never heard of it (started from the widget or a deep
        // link with its route armed): it is flying, there is nothing to start or to explain.
        if FlightThreadManager.isFlying(thread, flyingPlanId: runningFlight?.flightPlanId) { return .none }
        let registration = runningFlight?.aircraftRegistration?.trimmingCharacters(in: .whitespaces)
        return .flightInProgress(registration: registration?.isEmpty == false ? registration : nil)
    }
}
