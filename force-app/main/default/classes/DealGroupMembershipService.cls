/**
 * Deal Group membership for existing opportunities (user story 570809): find a Deal Group, check which
 * opportunities may be added or removed, link them, and remove them without ever deleting a record.
 *
 * A Deal Group is ACTIVE while none of its opportunities is Closed Won. An inactive Deal Group is frozen:
 * nothing can be added to it or removed from it.
 *
 * Eligibility to add: same DP account (AccountId) as the group, open (not Closed Won or Closed Lost), not
 * already in a Deal Group, owned by the seller, and not marked primary driver when the group already has one.
 * A group may hold Closed Lost opportunities and opportunities of other owners; the rules apply to the opportunity
 * being added. Removing needs the seller to own the opportunity; removing the primary driver requires the
 * seller to choose a replacement primary.
 *
 * Group details list every member the seller can see, open and closed, so the activity status is visible.
 */
public with sharing class DealGroupMembershipService {
    public static final String OP_ADD = 'Add';
    public static final String OP_REMOVE = 'Remove';
    private static final Integer MAX_GROUPS = 10;
    private static final Integer MAX_REFERENCES = 10;
    private static final Integer MAX_MATCHES = 5;
    public static final String OPP_FIELDS =
        'Id, Name, AccountId, Account.Name, OwnerId, Owner.Name, StageName, CloseDate, Amount, IsClosed, IsWon, ' +
        'Deal_Group_Id__c, Is_Primary_Driver__c';
    private static final Set<String> STOP_WORDS = new Set<String>{ 'the', 'and', 'of', 'to', 'for', 'from' };
    private static final Pattern REFERENCE_SUFFIX = Pattern.compile('(?i)\\s+(opportunity|opportunities|opps?|oppty|deal)$');
    /** A Deal Group Id inside a longer text, e.g. "deal group dG-0034" -> "dG-0034". */
    private static final Pattern DEAL_GROUP_TOKEN = Pattern.compile('(?i)(?<![A-Za-z0-9])DG\\s*-\\s*[A-Za-z0-9_]+');

    // ---------------------------------------------------------------- model

    public class DealGroup {
        public String dealGroupId;
        public DealOpportunityService.GroupState state;
        public List<Opportunity> members = new List<Opportunity>(); // the members the seller can see (open and closed)
        public Opportunity primary;

        public String accountName() {
            if (primary != null) {
                return primary.Account?.Name;
            }
            return members.isEmpty() ? null : members[0].Account?.Name;
        }

        public Boolean isActive() {
            return state == null || state.isActive();
        }

        public Integer primaryCount() {
            return state == null ? 0 : state.primaryCount;
        }

        public String detailText() {
            List<String> lines = new List<String>();
            String header = 'Deal Group ' + dealGroupId;
            if (String.isNotBlank(accountName())) {
                header += ' | DP Account: ' + accountName();
            }
            header += ' | ' + state.memberCount + (state.memberCount == 1 ? ' opportunity' : ' opportunities');
            header += ' | Primary Driver: ' + (primary != null ? primary.Name : (state.primaryCount > 0 ? 'not visible to you' : 'none'));
            header += ' | Status: ' + (isActive() ? 'Active' : 'INACTIVE (has a Closed Won opportunity, frozen)');
            lines.add(header);
            for (Opportunity m : members) {
                lines.add('- ' + describe(m));
            }
            Integer hidden = state.memberCount - members.size();
            if (hidden > 0) {
                lines.add('- plus ' + hidden + ' more ' + (hidden == 1 ? 'opportunity' : 'opportunities') + ' you do not have access to');
            }
            return String.join(lines, '\n');
        }
    }

    public class FindResult {
        public List<DealGroup> groups = new List<DealGroup>();
        public Integer totalFound = 0;
        public String message;
        public Boolean byDealGroupId = false; // the seller named the Deal Group by its exact Id
        public String requestedDealGroupId; // normalized exact Id, e.g. DG-0034
    }

    /** One opportunity the seller asked to add or remove, and whether that is allowed. */
    public class Candidate {
        public String reference;
        public Opportunity opp;
        public List<Opportunity> matches = new List<Opportunity>(); // more than one match: ask the seller which one
        public Boolean eligible = false;
        public Boolean ownerIsOnlyProblem = false;
        public List<String> reasons = new List<String>();
        public DealGroup conflictingGroup;
    }

    public class MembershipCheck {
        public String operation;
        public String dealGroupId;
        public DealGroup dealGroup;
        public List<String> groupErrors = new List<String>();
        public List<Candidate> candidates = new List<Candidate>();
        public Boolean needsReplacementPrimary = false;
        public List<Opportunity> replacementOptions = new List<Opportunity>();
        public Opportunity replacementPrimary;
        public String replacementError;

        public List<Opportunity> eligible() {
            List<Opportunity> result = new List<Opportunity>();
            for (Candidate c : candidates) {
                if (c.eligible) {
                    result.add(c.opp);
                }
            }
            return result;
        }

        /** True when every requested opportunity can be changed and nothing else is needed from the seller. */
        public Boolean isReady() {
            return groupErrors.isEmpty() && !candidates.isEmpty() && eligible().size() == candidates.size() &&
                replacementError == null && (!needsReplacementPrimary || replacementPrimary != null);
        }

        public String summaryText() {
            String verb = operation == OP_ADD ? 'add' : 'remove';
            List<String> lines = new List<String>();
            if (dealGroup != null) {
                lines.add(dealGroup.detailText());
                lines.add('');
            }
            if (!groupErrors.isEmpty()) {
                lines.add('Nothing can be ' + (operation == OP_ADD ? 'added to' : 'removed from') + ' ' + dealGroupId + ':');
                for (String e : groupErrors) {
                    lines.add('- ' + e);
                }
                if (dealGroup == null) {
                    return String.join(lines, '\n');
                }
                lines.add('');
            }
            for (Candidate c : candidates) {
                if (c.opp == null && c.matches.isEmpty()) {
                    lines.add('- No opportunity found for "' + c.reference + '" that you have access to' +
                        (operation == OP_REMOVE ? ' in ' + dealGroupId : '') + '.');
                } else if (c.opp == null) {
                    List<String> options = new List<String>();
                    for (Opportunity m : c.matches) {
                        options.add(describe(m));
                    }
                    lines.add('- "' + c.reference + '" matches more than one opportunity; ask which one:\n  - ' + String.join(options, '\n  - '));
                } else if (c.eligible) {
                    lines.add('- CAN ' + verb + ': ' + describe(c.opp));
                } else {
                    lines.add('- CANNOT ' + verb + ': ' + DealOpportunityService.recordLink(c.opp.Id, c.opp.Name) +
                        ' because ' + DealOpportunityService.joinReasons(c.reasons) + '.');
                    if (c.conflictingGroup != null) {
                        lines.add('  Conflicting ' + c.conflictingGroup.detailText().replace('\n', '\n  '));
                    }
                }
            }
            if (needsReplacementPrimary) {
                lines.add('');
                if (replacementPrimary != null) {
                    lines.add('New primary driver: ' + DealOpportunityService.recordLink(replacementPrimary.Id, replacementPrimary.Name) + '.');
                } else if (replacementOptions.isEmpty()) {
                    lines.add('The primary driver is being removed, but no remaining opportunity can become the primary driver ' +
                        '(it must be open and owned by you), so the primary driver cannot be removed.');
                } else {
                    if (replacementError != null) {
                        lines.add(replacementError);
                    }
                    List<String> options = new List<String>();
                    for (Opportunity m : replacementOptions) {
                        options.add(DealOpportunityService.recordLink(m.Id, m.Name));
                    }
                    lines.add('The primary driver is being removed. Ask the seller which opportunity becomes the new primary driver: ' +
                        String.join(options, ', ') + '.');
                }
            }
            return String.join(lines, '\n');
        }
    }

    public class ChangeResult {
        public Boolean success = false;
        public String message;
        public MembershipCheck check;
        public List<Opportunity> changed = new List<Opportunity>();
    }

    // ---------------------------------------------------------------- find

    /** Normalized Deal Group Id ("dG-0034" -> "DG-0034", leading zeros kept), or null when the text holds none. */
    public static String extractDealGroupId(String text) {
        if (String.isBlank(text)) {
            return null;
        }
        String compact = text.deleteWhitespace().toUpperCase();
        if (DealOpportunityService.DEAL_GROUP_FORMAT.matcher(compact).matches()) {
            return compact;
        }
        Matcher m = DEAL_GROUP_TOKEN.matcher(text);
        if (m.find()) {
            String token = m.group().deleteWhitespace().toUpperCase();
            if (DealOpportunityService.DEAL_GROUP_FORMAT.matcher(token).matches()) {
                return token;
            }
        }
        return null;
    }

    /** Finds Deal Groups by Deal Group Id, deal name, opportunity name, DP account name or the account CMAT ID. */
    public static FindResult find(String searchText) {
        FindResult result = new FindResult();
        String text = searchText == null ? '' : searchText.trim();
        if (String.isBlank(text)) {
            result.message = 'Ask the seller for the Deal Group Id, deal name, an opportunity in the group, the account or its CMAT ID.';
            return result;
        }
        Set<String> ids = new Set<String>();
        String exactId = extractDealGroupId(text);
        if (exactId != null) {
            ids.add(exactId);
            result.byDealGroupId = true;
            result.requestedDealGroupId = exactId;
        } else {
            String likeText = likePattern(stripSuffix(text));
            String exactText = stripSuffix(text);
            // Open and closed members count, so a Deal Group whose opportunities are all closed is still found.
            List<Opportunity> hits = [
                SELECT Deal_Group_Id__c
                FROM Opportunity
                WHERE Deal_Group_Id__c != NULL AND (Name LIKE :likeText OR Account.Name LIKE :likeText OR Deal_Group_Id__c LIKE :likeText OR Account.CMAT_ID__c = :exactText)
                WITH USER_MODE
                ORDER BY IsClosed, LastModifiedDate DESC
                LIMIT 200
            ];
            if (hits.isEmpty()) {
                for (Opportunity o : matchByWords(stripSuffix(text))) {
                    if (o.Deal_Group_Id__c != null) {
                        hits.add(o);
                    }
                }
            }
            for (Opportunity hit : hits) {
                ids.add(hit.Deal_Group_Id__c.toUpperCase());
            }
        }
        Map<String, DealGroup> groups = loadGroups(ids);
        result.totalFound = groups.size();
        for (DealGroup g : groups.values()) {
            if (result.groups.size() == MAX_GROUPS) {
                break;
            }
            result.groups.add(g);
        }
        if (groups.isEmpty()) {
            result.message = result.byDealGroupId
                ? 'Deal Group ' + exactId + ' does not exist.'
                : 'No Deal Group found for "' + text + '" that you have access to.';
        }
        return result;
    }

    /** Deal Groups keyed by upper-case Id: org-wide integrity state plus the members the seller can see (open and closed). */
    public static Map<String, DealGroup> loadGroups(Set<String> dealGroupIds) {
        Map<String, DealGroup> groups = new Map<String, DealGroup>();
        if (dealGroupIds.isEmpty()) {
            return groups;
        }
        Map<String, DealOpportunityService.GroupState> states = DealOpportunityService.groupStates(dealGroupIds);
        for (String dg : states.keySet()) {
            if (states.get(dg).exists()) {
                DealGroup g = new DealGroup();
                g.dealGroupId = dg;
                g.state = states.get(dg);
                groups.put(dg, g);
            }
        }
        if (groups.isEmpty()) {
            return groups;
        }
        Set<String> keys = groups.keySet();
        List<Opportunity> members = Database.queryWithBinds(
            'SELECT ' + OPP_FIELDS + ' FROM Opportunity WHERE Deal_Group_Id__c IN :keys ORDER BY IsClosed, Is_Primary_Driver__c DESC, Name LIMIT 1000',
            new Map<String, Object>{ 'keys' => keys },
            AccessLevel.USER_MODE
        );
        for (Opportunity m : members) {
            DealGroup g = groups.get(m.Deal_Group_Id__c.toUpperCase());
            if (g == null) {
                continue;
            }
            g.members.add(m);
            if (m.Is_Primary_Driver__c && g.primary == null) {
                g.primary = m;
            }
        }
        return groups;
    }

    // ---------------------------------------------------------------- eligibility

    /**
     * Checks each requested opportunity against the membership rules without changing anything.
     * References are opportunity Ids or names (an account name also finds its opportunities).
     */
    public static MembershipCheck check(String operation, String dealGroupId, List<String> references, String replacementPrimary) {
        MembershipCheck mc = new MembershipCheck();
        mc.operation = OP_REMOVE.equalsIgnoreCase(operation) ? OP_REMOVE : OP_ADD;
        String normalized = extractDealGroupId(dealGroupId);
        mc.dealGroupId = normalized != null ? normalized : (dealGroupId == null ? '' : dealGroupId.deleteWhitespace().toUpperCase());

        List<String> refs = new List<String>();
        for (String ref : references == null ? new List<String>() : references) {
            if (String.isNotBlank(ref)) {
                refs.add(ref.trim());
            }
        }
        if (!DealOpportunityService.DEAL_GROUP_FORMAT.matcher(mc.dealGroupId).matches()) {
            mc.groupErrors.add('"' + dealGroupId + '" is not a valid Deal Group Id (expected DG-XXXXX). Find the Deal Group first.');
            return mc;
        }
        mc.dealGroup = loadGroups(new Set<String>{ mc.dealGroupId }).get(mc.dealGroupId);
        if (mc.dealGroup == null) {
            mc.groupErrors.add('Deal Group ' + mc.dealGroupId + ' does not exist.');
            return mc;
        }
        if (!mc.dealGroup.isActive()) {
            mc.groupErrors.add(
                'Deal Group ' + mc.dealGroupId + ' is not active because it has a Closed Won opportunity. ' +
                'An inactive Deal Group is frozen: no opportunity can be added to it or removed from it.'
            );
            return mc;
        }
        if (refs.isEmpty()) {
            mc.groupErrors.add('No opportunity was given. Ask the seller which opportunities to ' + mc.operation.toLowerCase() + '.');
            return mc;
        }
        if (refs.size() > MAX_REFERENCES) {
            mc.groupErrors.add('At most ' + MAX_REFERENCES + ' opportunities can be changed at a time.');
            return mc;
        }
        if (mc.operation == OP_ADD) {
            checkAdd(mc, refs);
        } else {
            checkRemove(mc, refs, replacementPrimary);
        }
        return mc;
    }

    private static void checkAdd(MembershipCheck mc, List<String> refs) {
        DealGroup g = mc.dealGroup;
        Id me = UserInfo.getUserId();

        Set<Id> seen = new Set<Id>();
        List<Candidate> resolved = new List<Candidate>();
        Set<String> conflictingIds = new Set<String>();
        for (Candidate c : resolveVisibleAll(refs, g.state.accountId)) {
            if (c.opp != null && !seen.add(c.opp.Id)) {
                continue;
            }
            resolved.add(c);
            if (c.opp != null && String.isNotBlank(c.opp.Deal_Group_Id__c) && !c.opp.Deal_Group_Id__c.equalsIgnoreCase(g.dealGroupId)) {
                conflictingIds.add(c.opp.Deal_Group_Id__c.toUpperCase());
            }
        }
        Map<String, DealGroup> conflicting = loadGroups(conflictingIds);

        Integer primaries = g.state.primaryCount;
        for (Candidate c : resolved) {
            mc.candidates.add(c);
            if (c.opp == null) {
                continue;
            }
            Opportunity o = c.opp;
            Boolean notOwner = o.OwnerId != me;
            if (String.isNotBlank(o.Deal_Group_Id__c)) {
                if (o.Deal_Group_Id__c.equalsIgnoreCase(g.dealGroupId)) {
                    c.reasons.add('it is already in Deal Group ' + g.dealGroupId);
                } else {
                    c.reasons.add('it already belongs to Deal Group ' + o.Deal_Group_Id__c.toUpperCase() +
                        ' and an opportunity can only be in one Deal Group');
                    c.conflictingGroup = conflicting.get(o.Deal_Group_Id__c.toUpperCase());
                }
            }
            if (o.IsClosed) {
                c.reasons.add('it is already ' + (o.IsWon ? 'Closed Won' : 'Closed Lost') + ' (stage ' + o.StageName + ') and only open opportunities can be added');
            }
            if (g.state.accountId != null && o.AccountId != g.state.accountId) {
                c.reasons.add('it is for DP account ' + o.Account?.Name + ' but the Deal Group is for ' +
                    (String.isNotBlank(g.accountName()) ? g.accountName() : 'a different account'));
            }
            if (notOwner) {
                c.reasons.add('you are not the Opportunity Owner of this opportunity (owner: ' + o.Owner?.Name + ')');
            }
            if (o.Is_Primary_Driver__c && primaries > 0) {
                c.reasons.add('it is marked as a primary driver but the Deal Group already has a primary driver' +
                    (g.primary != null ? ' (' + g.primary.Name + ')' : '') + ', and a Deal Group has only one');
            }
            c.ownerIsOnlyProblem = notOwner && c.reasons.size() == 1;
            c.eligible = c.reasons.isEmpty() && mc.groupErrors.isEmpty();
            if (c.eligible && o.Is_Primary_Driver__c) {
                primaries++;
            }
        }
    }

    /** Stages at which an opportunity may leave a Deal Group (Prospecting/Qualification are the original stage names). */
    private static final Set<String> REMOVABLE_STAGES = new Set<String>{ 'Prospect', 'Qualify', 'Prospecting', 'Qualification' };

    /** Read in system mode so quotes the seller cannot see still count; class sharing still applies. */
    private static Map<Id, Integer> quoteCounts(Set<Id> oppIds) {
        Map<Id, Integer> counts = new Map<Id, Integer>();
        if (oppIds.isEmpty()) {
            return counts;
        }
        for (Opportunity o : [SELECT Total_of_Quotes__c FROM Opportunity WHERE Id IN :oppIds WITH SYSTEM_MODE]) {
            counts.put(o.Id, o.Total_of_Quotes__c == null ? 0 : Integer.valueOf(o.Total_of_Quotes__c));
        }
        return counts;
    }

    private static void checkRemove(MembershipCheck mc, List<String> refs, String replacementPrimary) {
        DealGroup g = mc.dealGroup;
        Id me = UserInfo.getUserId();
        Set<Id> removing = new Set<Id>();
        Set<Id> pendingIds = new Set<Id>();
        List<Candidate> pending = new List<Candidate>();
        Boolean removingPrimary = false;
        for (String ref : refs) {
            Candidate c = resolveAmong(ref, g.members);
            if (c.opp != null && pendingIds.contains(c.opp.Id)) {
                continue;
            }
            mc.candidates.add(c);
            if (c.opp == null) {
                continue;
            }
            if (c.opp.OwnerId != me) {
                c.reasons.add('you are not the Opportunity Owner of this opportunity (owner: ' + c.opp.Owner?.Name + ')');
                c.ownerIsOnlyProblem = true;
                continue;
            }
            if (!REMOVABLE_STAGES.contains(c.opp.StageName)) {
                c.reasons.add('it is at stage ' + c.opp.StageName + '; an opportunity can only be removed from a Deal Group at the Prospect or Qualify stage');
                continue;
            }
            pendingIds.add(c.opp.Id);
            pending.add(c);
        }

        Map<Id, Integer> quotes = quoteCounts(pendingIds);
        for (Candidate c : pending) {
            if ((quotes.get(c.opp.Id) ?? 0) > 0) {
                c.reasons.add('a quote has already been created on it, so it can no longer be removed from the Deal Group');
                continue;
            }
            c.eligible = true;
            removing.add(c.opp.Id);
            removingPrimary |= c.opp.Is_Primary_Driver__c;
        }

        // A group keeps one primary driver while it has members; the seller chooses the replacement.
        if (!removingPrimary || g.state.memberCount - removing.size() <= 0) {
            return;
        }
        mc.needsReplacementPrimary = true;
        for (Opportunity m : g.members) {
            if (!removing.contains(m.Id) && !m.IsClosed && m.OwnerId == me) {
                mc.replacementOptions.add(m);
            }
        }
        if (mc.replacementOptions.isEmpty()) {
            mc.replacementError = 'No remaining opportunity can become the primary driver.';
            return;
        }
        if (String.isBlank(replacementPrimary)) {
            return;
        }
        Candidate choice = resolveAmong(replacementPrimary.trim(), mc.replacementOptions);
        if (choice.opp != null) {
            mc.replacementPrimary = choice.opp;
        } else {
            mc.replacementError = '"' + replacementPrimary + '" is not one of the opportunities that can become the primary driver.';
        }
    }

    // ---------------------------------------------------------------- change

    /** Links the opportunities to the Deal Group: all or nothing, and only when every one is still eligible. */
    public static ChangeResult link(String dealGroupId, List<String> references) {
        ChangeResult cr = new ChangeResult();
        cr.check = check(OP_ADD, dealGroupId, references, null);
        if (!cr.check.isReady()) {
            cr.message = 'Nothing was linked. ' + cr.check.summaryText();
            return cr;
        }
        List<Opportunity> updates = new List<Opportunity>();
        for (Opportunity o : cr.check.eligible()) {
            updates.add(new Opportunity(Id = o.Id, Deal_Group_Id__c = cr.check.dealGroupId));
        }
        try {
            Database.update(updates, true, AccessLevel.USER_MODE);
        } catch (Exception e) {
            cr.message = 'Salesforce rejected the change, so nothing was linked: ' + e.getMessage();
            return cr;
        }
        cr.changed = cr.check.eligible();
        cr.success = true;
        return cr;
    }

    /**
     * Removes the opportunities from the Deal Group by clearing their Deal Group Id. Records are never
     * deleted. When the primary driver is removed the chosen replacement becomes the primary in the same update.
     */
    public static ChangeResult remove(String dealGroupId, List<String> references, String replacementPrimary) {
        ChangeResult cr = new ChangeResult();
        cr.check = check(OP_REMOVE, dealGroupId, references, replacementPrimary);
        if (!cr.check.isReady()) {
            cr.message = 'Nothing was removed. ' + cr.check.summaryText();
            return cr;
        }
        List<Opportunity> updates = new List<Opportunity>();
        for (Opportunity o : cr.check.eligible()) {
            updates.add(new Opportunity(Id = o.Id, Deal_Group_Id__c = null, Is_Primary_Driver__c = false));
        }
        if (cr.check.replacementPrimary != null) {
            updates.add(new Opportunity(Id = cr.check.replacementPrimary.Id, Is_Primary_Driver__c = true));
        }
        Savepoint sp = Database.setSavepoint();
        try {
            Database.update(updates, true, AccessLevel.USER_MODE);
            if (cr.check.replacementPrimary != null) {
            /*    // The replacement primary is a Primary change and is audited like one.
                DealGroupAuditService.Entry audit = DealGroupAuditService.primaryEntry(
                    DealGroupAuditService.PRIMARY_REPLACED,
                    cr.check.dealGroupId,
                    cr.check.dealGroup.primary?.Id ?? cr.check.dealGroup.state.primaryId,
                    cr.check.replacementPrimary.Id
                );
                audit.details = 'The primary driver was removed from the Deal Group and replaced.';
                DealGroupAuditService.log(audit);*/
            }
        } catch (Exception e) {
            Database.rollback(sp);
            cr.message = 'Salesforce rejected the change, so nothing was removed: ' + e.getMessage();
            return cr;
        }
        cr.changed = cr.check.eligible();
        cr.success = true;
        return cr;
    }

    // ---------------------------------------------------------------- resolution

    /** Finds one opportunity the seller can see by Id, opportunity name or account name. */
    public static Candidate resolveVisible(String reference, Id groupAccountId) {
        return resolveVisibleAll(new List<String>{ reference }, groupAccountId)[0];
    }

    /**
     * Resolves many references with at most three static queries (Ids, names, word fallback), whatever the
     * number of references. Returns one Candidate per reference, in the same order.
     */
    public static List<Candidate> resolveVisibleAll(List<String> references, Id groupAccountId) {
        List<Candidate> result = new List<Candidate>();
        List<Id> oppIds = new List<Id>();
        List<String> cleaned = new List<String>();
        Set<Id> idSet = new Set<Id>();
        Set<String> patterns = new Set<String>();
        for (String ref : references) {
            Candidate c = new Candidate();
            c.reference = ref;
            result.add(c);
            Id oppId = DealOpportunityService.toId(ref, Opportunity.SObjectType);
            String clean = oppId == null ? stripSuffix(ref) : null;
            oppIds.add(oppId);
            cleaned.add(clean);
            if (oppId != null) {
                idSet.add(oppId);
            } else if (String.isNotBlank(clean)) {
                patterns.add(likePattern(clean));
            }
        }

        Map<Id, Opportunity> byId = idSet.isEmpty()
            ? new Map<Id, Opportunity>()
            : new Map<Id, Opportunity>((List<Opportunity>) Database.queryWithBinds(
                'SELECT ' + OPP_FIELDS + ' FROM Opportunity WHERE Id IN :idSet',
                new Map<String, Object>{ 'idSet' => idSet },
                AccessLevel.USER_MODE
            ));
        List<Opportunity> named = queryLike(patterns);

        Map<Integer, List<Opportunity>> matchesByIndex = new Map<Integer, List<Opportunity>>();
        Set<String> wordPatterns = new Set<String>();
        for (Integer i = 0; i < references.size(); i++) {
            if (oppIds[i] != null) {
                Opportunity o = byId.get(oppIds[i]);
                matchesByIndex.put(i, o == null ? new List<Opportunity>() : new List<Opportunity>{ o });
                continue;
            }
            String needle = (cleaned[i] ?? '').toLowerCase();
            List<Opportunity> matches = new List<Opportunity>();
            if (String.isNotBlank(needle)) {
                for (Opportunity o : named) {
                    if (o.Name.toLowerCase().contains(needle) || (o.Account?.Name ?? '').toLowerCase().contains(needle)) {
                        matches.add(o);
                        if (matches.size() == 50) {
                            break;
                        }
                    }
                }
                if (matches.isEmpty() && words(cleaned[i]).size() >= 2) {
                    wordPatterns.add(likePattern(longestWord(words(cleaned[i]))));
                }
            }
            matchesByIndex.put(i, matches);
        }

        List<Opportunity> wordCandidates = queryLike(wordPatterns);

        for (Integer i = 0; i < references.size(); i++) {
            List<Opportunity> matches = matchesByIndex.get(i);
            if (oppIds[i] == null) {
                if (matches.isEmpty()) {
                    List<String> refWords = words(cleaned[i]);
                    if (refWords.size() >= 2) {
                        for (Opportunity o : wordCandidates) {
                            if (containsAllWords(o, refWords)) {
                                matches.add(o);
                            }
                        }
                    }
                }
                matches = narrow(matches, cleaned[i] ?? '', groupAccountId);
            }
            withMatches(result[i], matches);
        }
        return result;
    }

    /** One query for all LIKE patterns; SOQL cannot bind a list to LIKE, so each pattern gets its own bind. */
    private static List<Opportunity> queryLike(Set<String> patterns) {
        if (patterns.isEmpty()) {
            return new List<Opportunity>();
        }
        Map<String, Object> binds = new Map<String, Object>();
        List<String> clauses = new List<String>();
        for (String pattern : patterns) {
            String key = 'p' + binds.size();
            binds.put(key, pattern);
            clauses.add('Name LIKE :' + key + ' OR Account.Name LIKE :' + key);
        }
        return Database.queryWithBinds(
            'SELECT ' + OPP_FIELDS + ' FROM Opportunity WHERE ' + String.join(clauses, ' OR ') +
                ' ORDER BY IsClosed, Name LIMIT 2000',
            binds,
            AccessLevel.USER_MODE
        );
    }

    private static String longestWord(List<String> words) {
        String longest = words[0];
        for (String w : words) {
            if (w.length() > longest.length()) {
                longest = w;
            }
        }
        return longest;
    }

    /** "TCS agent test" finds "Acme - Cyber - TCS (agent test)": every word must appear in the name or account. */
    public static List<Opportunity> matchByWords(String reference) {
        List<String> words = words(reference);
        if (words.size() < 2) {
            return new List<Opportunity>();
        }
        String longest = words[0];
        for (String w : words) {
            if (w.length() > longest.length()) {
                longest = w;
            }
        }
        List<Opportunity> found = new List<Opportunity>();
        for (Opportunity o : (List<Opportunity>) Database.queryWithBinds(
            'SELECT ' + OPP_FIELDS + ' FROM Opportunity WHERE Name LIKE :likeText OR Account.Name LIKE :likeText ' +
                'ORDER BY IsClosed, Name LIMIT 200',
            new Map<String, Object>{ 'likeText' => likePattern(longest) },
            AccessLevel.USER_MODE
        )) {
            if (containsAllWords(o, words)) {
                found.add(o);
            }
        }
        return found;
    }

    private static List<String> words(String text) {
        List<String> result = new List<String>();
        for (String w : (text ?? '').toLowerCase().split('[^a-z0-9]+')) {
            if (w.length() > 1 && !STOP_WORDS.contains(w)) {
                result.add(w);
            }
        }
        return result;
    }

    private static Boolean containsAllWords(Opportunity o, List<String> words) {
        String haystack = (o.Name + ' ' + (o.Account?.Name ?? '')).toLowerCase();
        for (String w : words) {
            if (!haystack.contains(w)) {
                return false;
            }
        }
        return true;
    }

    /** Finds one opportunity in a known list by Id or (partial) name. */
    public static Candidate resolveAmong(String reference, List<Opportunity> options) {
        Candidate c = new Candidate();
        c.reference = reference;
        Id oppId = DealOpportunityService.toId(reference, Opportunity.SObjectType);
        String cleaned = stripSuffix(reference).toLowerCase();
        List<String> words = words(cleaned);
        List<Opportunity> matches = new List<Opportunity>();
        for (Opportunity o : options) {
            Boolean nameMatch = o.Name.toLowerCase().contains(cleaned) || (o.Account?.Name ?? '').toLowerCase().contains(cleaned) ||
                (!words.isEmpty() && containsAllWords(o, words));
            if (oppId != null ? o.Id == oppId : nameMatch) {
                matches.add(o);
            }
        }
        return withMatches(c, oppId != null ? matches : narrow(matches, cleaned, null));
    }

    /** Several matches: prefer an exact name, then opportunities of the Deal Group's account. */
    private static List<Opportunity> narrow(List<Opportunity> matches, String reference, Id groupAccountId) {
        if (matches.size() <= 1) {
            return matches;
        }
        List<Opportunity> exact = new List<Opportunity>();
        List<Opportunity> sameAccount = new List<Opportunity>();
        for (Opportunity o : matches) {
            if (o.Name.equalsIgnoreCase(reference)) {
                exact.add(o);
            }
            if (groupAccountId != null && o.AccountId == groupAccountId) {
                sameAccount.add(o);
            }
        }
        if (exact.size() == 1) {
            return exact;
        }
        return sameAccount.isEmpty() ? matches : sameAccount;
    }

    private static Candidate withMatches(Candidate c, List<Opportunity> matches) {
        if (matches.size() == 1) {
            c.opp = matches[0];
        } else {
            for (Integer i = 0; i < matches.size() && i < MAX_MATCHES; i++) {
                c.matches.add(matches[i]);
            }
        }
        return c;
    }

    // ---------------------------------------------------------------- helpers

    /** "Name (Primary Driver) | Account | Stage | Close Date | Owner" with a record link. */
    public static String describe(Opportunity o) {
        List<String> parts = new List<String>{
            DealOpportunityService.recordLink(o.Id, o.Name) + (o.Is_Primary_Driver__c ? ' (Primary Driver)' : '')
        };
        if (o.Account?.Name != null) {
            parts.add('Account: ' + o.Account.Name);
        }
        parts.add('Stage: ' + o.StageName + (o.IsClosed ? (o.IsWon ? ' (Closed Won)' : ' (Closed Lost)') : ''));
        if (o.CloseDate != null) {
            parts.add('Close Date: ' + String.valueOf(o.CloseDate));
        }
        if (o.Owner?.Name != null) {
            parts.add('Owner: ' + o.Owner.Name);
        }
        return String.join(parts, ' | ');
    }

    public static String stripSuffix(String text) {
        String result = text == null ? '' : text.trim();
        Matcher m = REFERENCE_SUFFIX.matcher(result);
        return m.find() && m.start() > 0 ? result.substring(0, m.start()).trim() : result;
    }

    public static String likePattern(String text) {
        return '%' + text.replace('\\', '\\\\').replace('%', '\\%').replace('_', '\\_') + '%';
    }
}