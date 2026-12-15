/**
 * Metadata-driven engine behind the Multi Deal Opportunity Agent actions.
 *
 * The field set comes from Deal_Field_Config__mdt, so fields can be added or
 * removed without code changes. Payload shape accepted by validate/createDeal:
 *
 * {
 *   "dealGroupId": "DG-12345",            // optional: join an existing Deal Group
 *   "shared": { "Channel__c": "Direct" }, // optional: Include_In_Sync__c values for every opportunity
 *   "reviewedDuplicateIds": "006...;006...", // optional: flagged duplicates the seller said are different deals
 *   "opportunities": [
 *     { "isPrimary": true, "fields": { "Name": "...", "AccountId": "Acme", "Channel__c": "Direct", ... } },
 *     { "isPrimary": false, "reuseSharedFields": true, "fields": { "Name": "...", "AccountId": "Acme", ... } }
 *   ]
 * }
 *
 * reuseSharedFields copies the primary driver's Include_In_Sync__c values into an opportunity;
 * values given in its own "fields" still win. Fields not in sync are never copied.
 * reviewedDuplicateIds holds the Ids of potential duplicates the seller has reviewed; only those are
 * no longer flagged, so the review cannot be skipped without first seeing the matches.
 * Keys may be field API names or config labels. Lookup values may be record Ids, names or (for the
 * account) the CMAT ID.
 *
 * Deal rules: one primary driver per group and the same DP account (AccountId) for every opportunity
 * in the group. A group may hold Closed Lost opportunities or opportunities of other owners. A Deal Group
 * is ACTIVE while none of its opportunities is Closed Won; an inactive Deal Group is frozen (nothing can
 * be added to it or removed from it). A new group gets the highest existing DG-<number> plus one.
 * New opportunities get the Standard record type.
 *
 * Joining an existing Deal Group (validation before the preview): when the group already has a primary
 * driver it is kept and every new opportunity is non-primary; when the group has no primary driver the
 * first new opportunity becomes its primary driver. The preview shows the result. Creation re-validates
 * WITHOUT these adjustments, so it never saves something different from the confirmed preview: if the
 * group changed in between, creation fails and nothing is saved.
 */
public with sharing class DealOpportunityService {
    public static final String DEAL_GROUP_PREFIX = 'DG-';
    private static final Long FIRST_DEAL_GROUP_NUMBER = 10000;
    private static final Integer MAX_DEAL_GROUP_DIGITS = 9;
    public static final String STANDARD_RECORD_TYPE = 'Standard';
    @TestVisible
    private static final Integer DUPLICATE_CLOSE_DATE_WINDOW_DAYS = 60;
    private static final Integer MAX_DUPLICATES_PER_OPPORTUNITY = 3;
    private static final Pattern DATE_TOKEN = Pattern.compile('(?i)^TODAY(?:\\s*([+-])\\s*(\\d+)\\s*([DWMY]))?$');
    public static final Pattern DEAL_GROUP_FORMAT = Pattern.compile('^DG-\\w+$');
    private static final Pattern NAME_NOISE = Pattern.compile('^["\'“‘]*(.*?)["\'”’]*[\\s.,;:!?]*$');
    /** Words that carry no deal context when comparing or searching opportunity names. */
    private static final Set<String> STOP_WORDS = new Set<String>{
        'the', 'and', 'for', 'with', 'of', 'to', 'in', 'on', 'a', 'an', 'deal', 'deals', 'opp', 'opps', 'oppty',
        'opportunity', 'opportunities', 'group', 'new', 'inc', 'corp', 'corporation', 'ltd', 'llc', 'co', 'company'
    };

    @TestVisible
    private static List<Deal_Field_Config__mdt> configOverride;

    public class DealOpportunityException extends Exception {
    }

    // ---------------------------------------------------------------- model

    public class FieldConfig implements Comparable {
        public String apiName;
        public String label;
        public String dataType;
        public String lookupObject;
        public String defaultValue; // Default_Value__c, else the field's own default in the org
        public String defaultDisplay; // defaultValue as the seller sees it, e.g. TODAY+4M as a date
        public String promptHint;
        public Boolean requiredOnCreate;
        public Boolean requiredForIndirect;
        public Boolean includeInSync;
        public String syncGroup; // Sync_Group__c: Required, MEDDICC, Solution & Tech Validation or Latest Note
        public Boolean syncOnly = false; // Sync_Only__c: synced between opportunities but never asked on create
        public Decimal sortOrder;
        public List<String> validValues;
        transient Schema.DescribeFieldResult describe;

        public Schema.DescribeFieldResult fieldDescribe() {
            return describe;
        }

        public Integer compareTo(Object other) {
            Decimal mine = sortOrder == null ? 9999 : sortOrder;
            Decimal theirs = ((FieldConfig) other).sortOrder == null ? 9999 : ((FieldConfig) other).sortOrder;
            return mine == theirs ? 0 : (mine < theirs ? -1 : 1);
        }
    }

    public class Issue {
        public Integer opportunityNumber; // 1-based; null means the whole deal
        public String field;
        public String code;
        public String message;
        public List<String> suggestions;
        public Boolean isConflict = false; // a Deal Group rule the seller cannot override (unlike potential duplicates)
    }

    public class ResolvedOpportunity {
        public Boolean isPrimary = false;
        public Map<String, Object> values = new Map<String, Object>();
        public Map<String, String> displayValues = new Map<String, String>();
        public Set<String> defaulted = new Set<String>(); // fields filled from the configured default
    }

    /** An existing open opportunity that may describe the same customer deal as a new one. */
    public class DuplicateMatch implements Comparable {
        public Integer opportunityNumber;
        public String newName;
        public Opportunity existing;
        public List<String> reasons = new List<String>();
        public Decimal score = 0;

        public Integer compareTo(Object other) {
            Decimal theirs = ((DuplicateMatch) other).score;
            return score == theirs ? 0 : (score > theirs ? -1 : 1);
        }
    }

    public class ValidationResult {
        public Boolean isValid = false;
        public String dealGroupId;
        public List<Issue> errors = new List<Issue>();
        public List<Issue> warnings = new List<Issue>();
        public List<ResolvedOpportunity> opportunities = new List<ResolvedOpportunity>();
        public List<DuplicateMatch> duplicates = new List<DuplicateMatch>();
        public Set<Id> reviewedDuplicateIds = new Set<Id>();
        public Set<Id> matchedDuplicateIds = new Set<Id>(); // every match, also those beyond the top ones shown
        public Integer sharedSourceIndex = 0;
        public String existingPrimaryReference; // an existing opportunity that becomes the primary driver of the new Deal Group
        public Opportunity existingPrimary;
        public String joiningGroupNote; // the joined Deal Group's account and primary driver, for the preview
        public Boolean primaryAssignedToNew = false; // the joined Deal Group had no primary driver: the first new opportunity becomes it
        transient Boolean autoAssignPrimary = true; // false during creation: never change the confirmed plan
        transient Id groupAccountId; // account of the joined Deal Group or of the existing primary driver
        transient DealGroupMembershipService.Candidate existingPrimaryCandidate;
        transient List<FieldConfig> configs = new List<FieldConfig>();

        public Boolean hasConflicts() {
            for (Issue i : errors) {
                if (i.isConflict) {
                    return true;
                }
            }
            return false;
        }

        public List<Issue> conflictIssues() {
            List<Issue> out = new List<Issue>();
            for (Issue i : errors) {
                if (i.isConflict) {
                    out.add(i);
                }
            }
            return out;
        }

        /** Problems with the entered values (not Deal Group conflicts). */
        public List<Issue> fieldIssues() {
            List<Issue> out = new List<Issue>();
            for (Issue i : errors) {
                if (!i.isConflict) {
                    out.add(i);
                }
            }
            return out;
        }

        /** Potential duplicates with the reasons each one was flagged. */
        public String duplicatesText() {
            List<String> lines = new List<String>();
            for (DuplicateMatch dm : duplicates) {
                lines.add(
                    '- Opportunity ' + dm.opportunityNumber + ' "' + dm.newName + '" may duplicate ' +
                    recordLink(dm.existing.Id, dm.existing.Name) + ' because it ' + joinReasons(dm.reasons) + '.'
                );
            }
            return String.join(lines, '\n');
        }

        /** Ids of the flagged existing opportunities, plus those already reviewed, for reviewedDuplicateIds. */
        public String duplicateIdsText() {
            Set<String> ids = new Set<String>();
            for (Id reviewed : reviewedDuplicateIds) {
                ids.add(reviewed);
            }
            for (Id matched : matchedDuplicateIds) {
                ids.add(matched);
            }
            return String.join(new List<String>(ids), ';');
        }

        /** Shared (Include In Sync) values of the primary driver, offered for reuse on the next opportunity. */
        public String sharedSummaryText() {
            List<String> lines = new List<String>();
            if (opportunities.isEmpty()) {
                return '';
            }
            ResolvedOpportunity source = opportunities[sharedSourceIndex];
            for (FieldConfig fc : configs) {
                if (fc.includeInSync && source.displayValues.containsKey(fc.apiName)) {
                    lines.add('- ' + fc.label + ': ' + source.displayValues.get(fc.apiName));
                }
            }
            return String.join(lines, '\n');
        }

        /** Labels of the fields that are never synced and must be asked for every opportunity. */
        public String perOpportunityFieldLabels() {
            List<String> labels = new List<String>();
            for (FieldConfig fc : configs) {
                if (!fc.includeInSync) {
                    labels.add(fc.label);
                }
            }
            return String.join(labels, ', ');
        }

        public String resolvedPayloadJson() {
            List<Object> opps = new List<Object>();
            for (ResolvedOpportunity ro : opportunities) {
                opps.add(new Map<String, Object>{ 'isPrimary' => ro.isPrimary, 'fields' => ro.values });
            }
            Map<String, Object> payload = new Map<String, Object>{ 'opportunities' => opps };
            if (!reviewedDuplicateIds.isEmpty()) {
                payload.put('reviewedDuplicateIds', duplicateIdsText());
            }
            if (String.isNotBlank(dealGroupId)) {
                payload.put('dealGroupId', dealGroupId);
            }
            if (existingPrimary != null) {
                payload.put('existingPrimaryOpportunity', existingPrimary.Id);
            }
            return JSON.serialize(payload);
        }

        public String previewText() {
            List<String> lines = new List<String>();
            lines.add(
                String.isNotBlank(dealGroupId)
                    ? 'Deal Group: joining existing ' + dealGroupId + (String.isNotBlank(joiningGroupNote) ? ' (' + joiningGroupNote + ')' : '')
                    : 'Deal Group: NEW (the next Deal Group Id, the highest existing number plus one, is assigned on creation)'
            );
            if (String.isNotBlank(dealGroupId) && !opportunities.isEmpty()) {
                lines.add('All ' + opportunities.size() + ' new ' + (opportunities.size() == 1 ? 'opportunity' : 'opportunities') +
                    ' will get Deal Group Id ' + dealGroupId + '.');
            }
            if (primaryAssignedToNew) {
                lines.add('Deal Group ' + dealGroupId + ' has no primary driver yet, so Opportunity 1 becomes its PRIMARY DRIVER.');
            }
            if (existingPrimary != null) {
                lines.add(
                    'Existing opportunity ' + recordLink(existingPrimary.Id, existingPrimary.Name) +
                    ' becomes the PRIMARY DRIVER and gets the same Deal Group Id'
                );
            }
            lines.add(
                opportunities.isEmpty()
                    ? 'No new opportunities will be created: the existing opportunity above is used as it is.'
                    : 'Opportunities to create: ' + opportunities.size()
            );
            lines.add('Record Type: ' + STANDARD_RECORD_TYPE);
            Integer n = 1;
            for (ResolvedOpportunity ro : opportunities) {
                lines.add('');
                lines.add('Opportunity ' + n++ + (ro.isPrimary ? ' (PRIMARY DRIVER)' : ''));
                lines.add('  - Primary Driver Opportunity: ' + (ro.isPrimary ? 'Yes' : 'No'));
                for (FieldConfig fc : configs) {
                    if (ro.displayValues.containsKey(fc.apiName)) {
                        lines.add(
                            '  - ' + fc.label + ': ' + ro.displayValues.get(fc.apiName) +
                            (ro.defaulted.contains(fc.apiName) ? ' (default)' : '')
                        );
                    }
                }
            }
            return String.join(lines, '\n');
        }
    }

    public class CreateResult {
        public Boolean success = false;
        public String dealGroupId;
        public String errorMessage;
        public ValidationResult validation;
        public List<Opportunity> created = new List<Opportunity>();
        public Opportunity existingPrimary; // the existing opportunity stamped as primary driver of the new Deal Group
    }

    public class ExistingDealGroupResult {
        public Account account;
        public List<Account> accountCandidates = new List<Account>();
        public Map<String, List<Opportunity>> oppsByDealGroup = new Map<String, List<Opportunity>>();
        public Set<String> inactiveDealGroupIds = new Set<String>(); // upper case; groups with a Closed Won opportunity
    }

    // ---------------------------------------------------------------- config

    /** Fields used when creating opportunities: every active config except the sync-only ones. */
    public static List<FieldConfig> loadCreateConfig(List<Issue> warnings) {
        List<FieldConfig> configs = new List<FieldConfig>();
        for (FieldConfig fc : loadConfig(warnings)) {
            if (!fc.syncOnly) {
                configs.add(fc);
            }
        }
        return configs;
    }

    public static List<FieldConfig> loadConfig(List<Issue> warnings) {
        List<Deal_Field_Config__mdt> rows = configOverride != null
            ? configOverride
            : Deal_Field_Config__mdt.getAll().values();
        Map<String, Schema.SObjectField> oppFields = Schema.SObjectType.Opportunity.fields.getMap();

        List<FieldConfig> configs = new List<FieldConfig>();
        for (Deal_Field_Config__mdt row : rows) {
            if (!row.Is_Active__c || String.isBlank(row.Field_API_Name__c)) {
                continue;
            }
            Schema.SObjectField token = oppFields.get(row.Field_API_Name__c.trim().toLowerCase());
            if (token == null) {
                warnings.add(
                    newIssue(
                        null,
                        row.Field_API_Name__c,
                        'FIELD_NOT_IN_ORG',
                        'Configured field ' + row.Field_API_Name__c + ' does not exist on Opportunity and is skipped.',
                        null
                    )
                );
                continue;
            }
            FieldConfig fc = new FieldConfig();
            fc.describe = token.getDescribe();
            fc.apiName = fc.describe.getName();
            fc.label = String.isNotBlank(row.MasterLabel) ? row.MasterLabel : fc.describe.getLabel();
            fc.dataType = String.isNotBlank(row.Data_Type__c) ? row.Data_Type__c : 'Text';
            fc.lookupObject = row.Lookup_Object__c;
            fc.defaultValue = row.Default_Value__c;
            fc.promptHint = row.Prompt_Hint__c;
            fc.requiredOnCreate = row.Is_Required_On_Create__c;
            fc.requiredForIndirect = row.Is_Required_For_Indirect__c;
            fc.includeInSync = row.Include_In_Sync__c;
            fc.syncGroup = row.Sync_Group__c;
            fc.syncOnly = row.Sync_Only__c == true;
            fc.sortOrder = row.Sort_Order__c;
            String orgDefault = fc.describe.getDefaultValue() == null ? null : String.valueOf(fc.describe.getDefaultValue());
            if (fc.dataType == 'Picklist') {
                fc.validValues = new List<String>();
                for (Schema.PicklistEntry pe : fc.describe.getPicklistValues()) {
                    if (pe.isActive()) {
                        fc.validValues.add(pe.getValue());
                        if (pe.isDefaultValue()) {
                            orgDefault = pe.getValue();
                        }
                    }
                }
            }
            if (String.isBlank(fc.defaultValue) && String.isNotBlank(orgDefault) && fc.dataType != 'Lookup') {
                fc.defaultValue = orgDefault;
            }
            fc.defaultDisplay = fc.defaultValue;
            if (fc.dataType == 'Date' && String.isNotBlank(fc.defaultValue) && parseDate(fc.defaultValue) != null) {
                fc.defaultDisplay = String.valueOf(parseDate(fc.defaultValue));
            }
            configs.add(fc);
        }
        configs.sort();
        return configs;
    }

    // ---------------------------------------------------------------- validate

    /** Validation before the preview: primary flags are adjusted to the joined Deal Group's state. */
    public static ValidationResult validate(String payloadJson) {
        return validate(payloadJson, true);
    }

    /**
     * autoAssignPrimary = true (preview): when joining a Deal Group the existing primary driver is kept and new
     * opportunities become non-primary, or the first new opportunity becomes primary when the group has none.
     * autoAssignPrimary = false (creation): the confirmed payload is checked as it is and never changed.
     */
    public static ValidationResult validate(String payloadJson, Boolean autoAssignPrimary) {
        ValidationResult result = new ValidationResult();
        result.autoAssignPrimary = autoAssignPrimary != false;
        Map<String, Object> payload;
        try {
            payload = (Map<String, Object>) JSON.deserializeUntyped(payloadJson);
        } catch (Exception e) {
            result.errors.add(
                newIssue(null, null, 'INVALID_JSON', 'The deal payload is not valid JSON: ' + e.getMessage(), null)
            );
            return result;
        }

        result.configs = loadCreateConfig(result.warnings);
        Map<String, FieldConfig> configByKey = new Map<String, FieldConfig>();
        for (FieldConfig fc : result.configs) {
            configByKey.put(fc.apiName.toLowerCase(), fc);
            configByKey.put(fc.label.toLowerCase(), fc);
        }

        result.dealGroupId = asString(payload.get('dealGroupId'));
        if (result.dealGroupId != null) {
            // "dG-0034" and "DG-0034" are the same Deal Group; leading zeros are kept.
            result.dealGroupId = result.dealGroupId.deleteWhitespace().toUpperCase();
        }
        result.existingPrimaryReference = asString(payload.get('existingPrimaryOpportunity'));
        if (result.dealGroupId != null && DEAL_GROUP_FORMAT.matcher(result.dealGroupId).matches()) {
            // A new opportunity for an existing Deal Group belongs to the group's account unless the seller says otherwise.
            String dg = result.dealGroupId;
            GroupState gs = groupStates(new Set<String>{ dg }).get(dg);
            result.groupAccountId = gs == null ? null : gs.accountId;
        }
        if (result.existingPrimaryReference != null) {
            result.existingPrimaryCandidate = DealGroupMembershipService.resolveVisible(result.existingPrimaryReference, null);
            if (result.existingPrimaryCandidate.opp != null && result.groupAccountId == null) {
                result.groupAccountId = result.existingPrimaryCandidate.opp.AccountId;
            }
        }
        Object reviewed = payload.get('reviewedDuplicateIds');
        List<String> reviewedRefs = new List<String>();
        if (reviewed instanceof List<Object>) {
            for (Object ref : (List<Object>) reviewed) {
                reviewedRefs.add(asString(ref));
            }
        } else if (asString(reviewed) != null) {
            reviewedRefs = asString(reviewed).split('[;,\\s]+');
        }
        for (String ref : reviewedRefs) {
            Id oppId = toId(ref, Opportunity.SObjectType);
            if (oppId != null) {
                result.reviewedDuplicateIds.add(oppId);
            }
        }
        Map<String, String> shared = normalizeKeys(asMap(payload.get('shared')), configByKey, null, true, result);

        List<Object> rawOpps = payload.get('opportunities') instanceof List<Object>
            ? (List<Object>) payload.get('opportunities')
            : new List<Object>();
        if (rawOpps.isEmpty() && result.existingPrimaryReference == null) {
            result.errors.add(
                newIssue(null, null, 'NO_OPPORTUNITIES', 'At least one opportunity must be provided.', null)
            );
            return result;
        }

        // First pass: each opportunity's own values, primary flag and reuse choice.
        List<Map<String, String>> ownValues = new List<Map<String, String>>();
        List<Boolean> reuseFlags = new List<Boolean>();
        Integer sourceIndex;
        for (Integer i = 0; i < rawOpps.size(); i++) {
            Map<String, Object> opp = asMap(rawOpps[i]);
            Map<String, Object> fieldMap = opp.containsKey('fields') ? asMap(opp.get('fields')).clone() : opp.clone();
            Object primaryFlag = opp.containsKey('isPrimary')
                ? opp.get('isPrimary')
                : (fieldMap.containsKey('isPrimary') ? fieldMap.get('isPrimary') : fieldMap.get('Is_Primary_Driver__c'));
            for (String flagKey : new List<String>{ 'isPrimary', 'Is_Primary_Driver__c', 'reuseSharedFields', 'duplicatesReviewed' }) {
                fieldMap.remove(flagKey);
            }
            ownValues.add(normalizeKeys(fieldMap, configByKey, i + 1, false, result));
            reuseFlags.add(toBoolean(opp.get('reuseSharedFields')) == true);

            ResolvedOpportunity ro = new ResolvedOpportunity();
            // With an existing primary driver, every new opportunity is a non-primary member of the new group.
            ro.isPrimary = toBoolean(primaryFlag) == true && result.existingPrimaryReference == null;
            if (ro.isPrimary && sourceIndex == null) {
                sourceIndex = i;
            }
            result.opportunities.add(ro);
        }
        // Shared values are reused from the primary driver (or the first opportunity when joining a group).
        result.sharedSourceIndex = sourceIndex == null ? 0 : sourceIndex;
        Map<String, String> reusable = shared.clone();
        for (FieldConfig fc : result.configs) {
            if (fc.includeInSync && !ownValues.isEmpty() && ownValues[result.sharedSourceIndex].containsKey(fc.apiName)) {
                reusable.put(fc.apiName, ownValues[result.sharedSourceIndex].get(fc.apiName));
            }
        }

        // Merge layers per opportunity: config default < reused shared values < opportunity-specific.
        List<Map<String, String>> rawValues = new List<Map<String, String>>();
        for (Integer i = 0; i < ownValues.size(); i++) {
            Map<String, String> own = ownValues[i];
            Map<String, String> inherited = reuseFlags[i] && i != result.sharedSourceIndex ? reusable : shared;
            Map<String, String> merged = new Map<String, String>();
            for (FieldConfig fc : result.configs) {
                Boolean canInherit = fc.includeInSync && inherited.containsKey(fc.apiName);
                if (own.containsKey(fc.apiName)) {
                    merged.put(fc.apiName, own.get(fc.apiName));
                    if (canInherit && i != result.sharedSourceIndex && inherited.get(fc.apiName) != own.get(fc.apiName)) {
                        result.warnings.add(
                            newIssue(
                                i + 1,
                                fc.label,
                                'SHARED_VALUE_OVERRIDDEN',
                                fc.label + ' was changed for this opportunity (reused value: ' + inherited.get(fc.apiName) + ').',
                                null
                            )
                        );
                    }
                } else if (canInherit) {
                    merged.put(fc.apiName, inherited.get(fc.apiName));
                } else if (fc.apiName == 'AccountId' && result.groupAccountId != null) {
                    merged.put(fc.apiName, String.valueOf(result.groupAccountId));
                } else if (String.isNotBlank(fc.defaultValue)) {
                    merged.put(fc.apiName, fc.defaultValue);
                    result.opportunities[i].defaulted.add(fc.apiName);
                }
            }
            rawValues.add(merged);
        }

        Set<String> notCreateableReported = new Set<String>();
        for (Integer i = 0; i < rawValues.size(); i++) {
            Map<String, String> raw = rawValues[i];
            ResolvedOpportunity ro = result.opportunities[i];
            Boolean indirect = 'indirect'.equalsIgnoreCase(raw.get('Channel__c'));

            for (FieldConfig fc : result.configs) {
                String value = raw.get(fc.apiName);
                if (String.isBlank(value)) {
                    if (fc.requiredOnCreate || (indirect && fc.requiredForIndirect)) {
                        String why = fc.requiredOnCreate ? ' is required.' : ' is required for the Indirect channel.';
                        result.errors.add(
                            newIssue(
                                i + 1,
                                fc.label,
                                'MISSING_REQUIRED',
                                fc.label + why + (String.isNotBlank(fc.promptHint) ? ' ' + fc.promptHint : ''),
                                fc.validValues
                            )
                        );
                    }
                    continue;
                }
                if (!fc.describe.isCreateable()) {
                    if (notCreateableReported.add(fc.apiName)) {
                        result.errors.add(
                            newIssue(
                                null,
                                fc.label,
                                'FIELD_NOT_CREATEABLE',
                                'You do not have permission to set ' + fc.label + ' on new opportunities.',
                                null
                            )
                        );
                    }
                    continue;
                }
                if (fc.dataType != 'Lookup') {
                    convertValue(fc, value.trim(), i + 1, ro, result);
                }
            }
        }

        resolveLookups(rawValues, result);
        checkLookupAccountConsistency(result);
        resolveExistingPrimary(result);
        checkDealRules(result);

        result.isValid = result.errors.isEmpty();
        if (result.fieldIssues().isEmpty()) {
            // Conflicts and duplicates are reported together, so the seller sees every problem in one go.
            findPotentialDuplicates(result);
        }
        return result;
    }

    private static Map<String, String> normalizeKeys(
        Map<String, Object> source,
        Map<String, FieldConfig> configByKey,
        Integer oppNumber,
        Boolean isShared,
        ValidationResult result
    ) {
        Map<String, String> normalized = new Map<String, String>();
        for (String key : source.keySet()) {
            String value = asString(source.get(key));
            if (value == null) {
                continue;
            }
            FieldConfig fc = configByKey.get(key.trim().toLowerCase());
            if (fc == null) {
                result.errors.add(
                    newIssue(
                        oppNumber,
                        key,
                        'UNKNOWN_FIELD',
                        key + ' is not a field the agent can set when creating opportunities.',
                        null
                    )
                );
            } else if (isShared && !fc.includeInSync) {
                result.errors.add(
                    newIssue(
                        null,
                        fc.label,
                        'NOT_SHAREABLE',
                        fc.label + ' is not a shared deal field. Ask the seller for it for each opportunity.',
                        null
                    )
                );
            } else {
                normalized.put(fc.apiName, value);
            }
        }
        return normalized;
    }

    private static void convertValue(FieldConfig fc, String value, Integer oppNumber, ResolvedOpportunity ro, ValidationResult result) {
        switch on fc.dataType {
            when 'Picklist' {
                String match;
                for (String valid : fc.validValues) {
                    if (valid.equalsIgnoreCase(value)) {
                        match = valid;
                        break;
                    }
                }
                if (match == null && !fc.validValues.isEmpty()) {
                    result.errors.add(
                        newIssue(
                            oppNumber,
                            fc.label,
                            'INVALID_PICKLIST',
                            '"' + value + '" is not a valid ' + fc.label + '.',
                            fc.validValues
                        )
                    );
                    return;
                }
                put(ro, fc, match != null ? match : value, match != null ? match : value);
            }
            when 'Date' {
                Date d = parseDate(value);
                if (d == null) {
                    result.errors.add(
                        newIssue(
                            oppNumber,
                            fc.label,
                            'INVALID_DATE',
                            '"' + value + '" is not a valid date for ' + fc.label + '. Use YYYY-MM-DD.',
                            null
                        )
                    );
                    return;
                }
                if (d < Date.today()) {
                    result.warnings.add(
                        newIssue(oppNumber, fc.label, 'DATE_IN_PAST', fc.label + ' ' + d.format() + ' is in the past.', null)
                    );
                }
                put(ro, fc, d, String.valueOf(d));
            }
            when 'Number' {
                try {
                    Decimal num = Decimal.valueOf(value.replace(',', ''));
                    put(ro, fc, num, num.format());
                } catch (Exception e) {
                    result.errors.add(
                        newIssue(oppNumber, fc.label, 'INVALID_NUMBER', '"' + value + '" is not a valid number for ' + fc.label + '.', null)
                    );
                }
            }
            when 'Checkbox' {
                Boolean b = toBoolean(value);
                if (b == null) {
                    result.errors.add(
                        newIssue(oppNumber, fc.label, 'INVALID_CHECKBOX', fc.label + ' must be true or false.', null)
                    );
                    return;
                }
                put(ro, fc, b, b ? 'Yes' : 'No');
            }
            when else {
                Integer maxLength = fc.describe.getLength();
                if (maxLength > 0 && value.length() > maxLength) {
                    result.errors.add(
                        newIssue(
                            oppNumber,
                            fc.label,
                            'TOO_LONG',
                            fc.label + ' is ' + value.length() + ' characters; the maximum is ' + maxLength + '.',
                            null
                        )
                    );
                    return;
                }
                put(ro, fc, value, value);
            }
        }
    }

    private static void resolveLookups(List<Map<String, String>> rawValues, ValidationResult result) {
        Map<String, Set<String>> valuesByObject = new Map<String, Set<String>>();
        for (FieldConfig fc : result.configs) {
            if (fc.dataType != 'Lookup' || !fc.describe.isCreateable()) {
                continue;
            }
            for (Map<String, String> raw : rawValues) {
                if (String.isNotBlank(raw.get(fc.apiName))) {
                    String obj = lookupObjectFor(fc);
                    if (!valuesByObject.containsKey(obj)) {
                        valuesByObject.put(obj, new Set<String>());
                    }
                    valuesByObject.get(obj).add(raw.get(fc.apiName).trim());
                }
            }
        }

        Map<String, LookupIndex> indexByObject = new Map<String, LookupIndex>();
        for (String obj : valuesByObject.keySet()) {
            indexByObject.put(obj, new LookupIndex(obj, valuesByObject.get(obj)));
        }

        // The account is resolved first, so a contact with a common name can be matched to the chosen account.
        List<FieldConfig> lookupOrder = new List<FieldConfig>();
        for (FieldConfig fc : result.configs) {
            if (fc.apiName == 'AccountId') {
                lookupOrder.add(fc);
            }
        }
        for (FieldConfig fc : result.configs) {
            if (fc.apiName != 'AccountId') {
                lookupOrder.add(fc);
            }
        }
        for (Integer i = 0; i < rawValues.size(); i++) {
            for (FieldConfig fc : lookupOrder) {
                String value = rawValues[i].get(fc.apiName);
                if (fc.dataType != 'Lookup' || String.isBlank(value) || !fc.describe.isCreateable()) {
                    continue;
                }
                value = value.trim();
                LookupIndex idx = indexByObject.get(lookupObjectFor(fc));
                if (idx.invalidObject) {
                    result.errors.add(
                        newIssue(
                            null,
                            fc.label,
                            'CONFIG_ERROR',
                            'Lookup object ' + lookupObjectFor(fc) + ' configured for ' + fc.label + ' is not available.',
                            null
                        )
                    );
                    continue;
                }
                List<SObject> matches = idx.find(value);
                Object chosenAccount = result.opportunities[i].values.get('AccountId');
                if (matches.size() > 1 && idx.hasAccount && chosenAccount instanceof Id) {
                    // Several people share a name: prefer the one that belongs to the selected account.
                    List<SObject> onAccount = new List<SObject>();
                    for (SObject rec : matches) {
                        if (rec.get('AccountId') == chosenAccount) {
                            onAccount.add(rec);
                        }
                    }
                    if (!onAccount.isEmpty()) {
                        matches = onAccount;
                    }
                }
                if (matches.isEmpty() && idx.hasAccount && chosenAccount instanceof Id) {
                    // "Jane" or "jane buyer acme": a partial name is enough when only one such record is on the chosen account;
                    // several are offered as the options.
                    matches = idx.similarOnAccount(value, (Id) chosenAccount);
                }
                if (matches.isEmpty() && idx.objectName == 'Account') {
                    // A partial account name is enough when only one account contains it; several are offered as options.
                    matches = idx.similar(value);
                    if (matches.size() > 1) {
                        List<SObject> exact = new List<SObject>();
                        for (SObject rec : matches) {
                            String recName = ((String) rec.get('Name')).toLowerCase();
                            if (recName == value.toLowerCase() || recName == cleanName(value).toLowerCase()) {
                                exact.add(rec);
                            }
                        }
                        if (exact.size() == 1) {
                            matches = exact;
                        }
                    }
                }
                if (matches.size() == 1) {
                    SObject rec = matches[0];
                    put(result.opportunities[i], fc, rec.Id, (String) rec.get('Name'));
                } else if (matches.size() > 1) {
                    result.errors.add(
                        newIssue(
                            i + 1,
                            fc.label,
                            'AMBIGUOUS_LOOKUP',
                            'More than one ' + idx.objectLabel + ' matches "' + value + '". Ask the seller which one they mean.',
                            idx.describeRecords(matches)
                        )
                    );
                } else {
                    result.errors.add(
                        newIssue(
                            i + 1,
                            fc.label,
                            'LOOKUP_NOT_FOUND',
                            'No ' + idx.objectLabel + ' found for "' + value + '" that you have access to' +
                                (idx.objectName == 'Account' ? ' (searched by name and CMAT ID)' : '') + '.',
                            idx.describeRecords(idx.similar(value))
                        )
                    );
                }
            }
        }
    }

    private static String lookupObjectFor(FieldConfig fc) {
        if (String.isNotBlank(fc.lookupObject)) {
            return fc.lookupObject.trim();
        }
        List<Schema.SObjectType> refs = fc.describe.getReferenceTo();
        return refs.isEmpty() ? '' : refs[0].getDescribe().getName();
    }

    /** Resolves record Ids, names and (for accounts) CMAT IDs for one lookup object with a single user-mode query. */
    private class LookupIndex {
        Boolean invalidObject = false;
        String objectName;
        Schema.SObjectType sType;
        String objectLabel;
        Boolean hasAccount = false;
        Map<Id, SObject> byId = new Map<Id, SObject>();
        Map<String, List<SObject>> byName = new Map<String, List<SObject>>();
        Map<String, SObject> byCmat = new Map<String, SObject>(); // Account only: CMAT_ID__c in lower case
        Integer similarSearches = 0;

        LookupIndex(String objectName, Set<String> values) {
            this.objectName = objectName;
            sType = Schema.getGlobalDescribe().get(objectName);
            if (sType == null) {
                invalidObject = true;
                return;
            }
            Schema.DescribeSObjectResult d = sType.getDescribe();
            objectLabel = d.getLabel();
            hasAccount = d.fields.getMap().containsKey('accountid');

            Set<Id> ids = new Set<Id>();
            Set<String> names = new Set<String>();
            for (String v : values) {
                Id asId = toId(v, sType);
                if (asId != null) {
                    ids.add(asId);
                } else {
                    names.add(v);
                    names.add(cleanName(v));
                }
            }
            String query =
                'SELECT ' + selectFields() + ' FROM ' + d.getName() +
                ' WHERE Id IN :ids OR Name IN :names' +
                (objectName == 'Account' ? ' OR CMAT_ID__c IN :names' : '') + ' LIMIT 2000';
            for (SObject rec : Database.queryWithBinds(
                query,
                new Map<String, Object>{ 'ids' => ids, 'names' => names },
                AccessLevel.USER_MODE
            )) {
                byId.put(rec.Id, rec);
                if (objectName == 'Account' && rec.get('CMAT_ID__c') != null) {
                    byCmat.put(((String) rec.get('CMAT_ID__c')).toLowerCase(), rec);
                }
                String key = ((String) rec.get('Name')).toLowerCase();
                if (!byName.containsKey(key)) {
                    byName.put(key, new List<SObject>());
                }
                byName.get(key).add(rec);
            }
        }

        String selectFields() {
            String base = hasAccount ? 'Id, Name, AccountId, Account.Name' : 'Id, Name';
            return objectName == 'Account' ? base + ', CMAT_ID__c' : base;
        }

        List<SObject> find(String value) {
            Id asId = toId(value, sType);
            if (asId != null) {
                return byId.containsKey(asId) ? new List<SObject>{ byId.get(asId) } : new List<SObject>();
            }
            if (objectName == 'Account') {
                // The CMAT ID is unique, so an exact CMAT match is the account.
                SObject byCmatId = byCmat.get(cleanName(value).toLowerCase());
                if (byCmatId != null) {
                    return new List<SObject>{ byCmatId };
                }
            }
            List<SObject> found = byName.get(value.toLowerCase()) ?? byName.get(cleanName(value).toLowerCase());
            return found == null ? new List<SObject>() : found;
        }

        List<SObject> similar(String value) {
            if (similarSearches++ >= 10 || toId(value, sType) != null) {
                return new List<SObject>();
            }
            String cleaned = cleanName(value);
            String pattern = '%' + cleaned.replace('\\', '\\\\').replace('%', '\\%').replace('_', '\\_') + '%';
            List<SObject> found = Database.queryWithBinds(
                'SELECT ' + selectFields() + ' FROM ' + objectName + ' WHERE Name LIKE :pattern ORDER BY Name LIMIT 10',
                new Map<String, Object>{ 'pattern' => pattern },
                AccessLevel.USER_MODE
            );
            if (!found.isEmpty()) {
                return found;
            }
            // Punctuation, spacing or word order differ ("Acme, Inc." / "Inc Acme"): every typed word must be in the name.
            List<String> clauses = new List<String>();
            Map<String, Object> binds = new Map<String, Object>();
            for (String word : cleaned.split('[^A-Za-z0-9]+')) {
                if (word.length() >= 2 && clauses.size() < 6) {
                    binds.put('w' + clauses.size(), '%' + word + '%');
                    clauses.add('Name LIKE :w' + clauses.size());
                }
            }
            if (clauses.isEmpty()) {
                return found;
            }
            return Database.queryWithBinds(
                'SELECT ' + selectFields() + ' FROM ' + objectName + ' WHERE ' + String.join(clauses, ' AND ') + ' ORDER BY Name LIMIT 10',
                binds,
                AccessLevel.USER_MODE
            );
        }

        /** Records on the account whose name contains the value, or every word of it. */
        List<SObject> similarOnAccount(String value, Id accountId) {
            if (similarSearches++ >= 10 || toId(value, sType) != null) {
                return new List<SObject>();
            }
            String cleaned = cleanName(value);
            String pattern = '%' + cleaned.replace('\\', '\\\\').replace('%', '\\%').replace('_', '\\_') + '%';
            List<SObject> found = Database.queryWithBinds(
                'SELECT ' + selectFields() + ' FROM ' + objectName + ' WHERE AccountId = :accountId AND Name LIKE :pattern ORDER BY Name LIMIT 5',
                new Map<String, Object>{ 'accountId' => accountId, 'pattern' => pattern },
                AccessLevel.USER_MODE
            );
            if (!found.isEmpty()) {
                return found;
            }
            // Words the seller typed that are not in the name (for example the account name) are ignored:
            // the records sharing the most words win.
            List<SObject> best = new List<SObject>();
            Integer bestCount = 0;
            List<String> typedWords = new List<String>();
            for (String word : cleaned.toLowerCase().split('[^a-z0-9]+')) {
                if (word.length() >= 3) {
                    typedWords.add(word);
                }
            }
            for (SObject rec : Database.queryWithBinds(
                'SELECT ' + selectFields() + ' FROM ' + objectName + ' WHERE AccountId = :accountId ORDER BY Name LIMIT 200',
                new Map<String, Object>{ 'accountId' => accountId },
                AccessLevel.USER_MODE
            )) {
                String recName = ((String) rec.get('Name')).toLowerCase();
                Integer count = 0;
                for (String word : typedWords) {
                    if (recName.contains(word)) {
                        count++;
                    }
                }
                if (count > 0 && count > bestCount) {
                    best = new List<SObject>{ rec };
                    bestCount = count;
                } else if (count > 0 && count == bestCount) {
                    best.add(rec);
                }
            }
            return best;
        }

        List<String> describeRecords(List<SObject> records) {
            List<String> out = new List<String>();
            for (SObject rec : records) {
                String text = (String) rec.get('Name');
                if (hasAccount && rec.getSObject('Account') != null) {
                    text += ' - ' + rec.getSObject('Account').get('Name');
                }
                if (objectName == 'Account' && rec.get('CMAT_ID__c') != null) {
                    text += ' (CMAT ID: ' + rec.get('CMAT_ID__c') + ')';
                }
                out.add(text);
            }
            return out;
        }
    }

    /** Rejects a resolved lookup record (e.g. Primary Contact) that is not linked to the opportunity's account. */
    private static void checkLookupAccountConsistency(ValidationResult result) {
        Map<Id, Id> accountByRecord = new Map<Id, Id>();
        Map<String, Set<Id>> idsByObject = new Map<String, Set<Id>>();
        for (FieldConfig fc : result.configs) {
            if (fc.dataType != 'Lookup' || fc.apiName == 'AccountId') {
                continue;
            }
            for (ResolvedOpportunity ro : result.opportunities) {
                Object v = ro.values.get(fc.apiName);
                if (v instanceof Id) {
                    String obj = ((Id) v).getSObjectType().getDescribe().getName();
                    if (!idsByObject.containsKey(obj)) {
                        idsByObject.put(obj, new Set<Id>());
                    }
                    idsByObject.get(obj).add((Id) v);
                }
            }
        }
        for (String obj : idsByObject.keySet()) {
            if (!Schema.describeSObjects(new List<String>{ obj })[0].fields.getMap().containsKey('accountid')) {
                continue;
            }
            Set<Id> ids = idsByObject.get(obj);
            for (SObject rec : Database.queryWithBinds(
                'SELECT Id, AccountId FROM ' + obj + ' WHERE Id IN :ids',
                new Map<String, Object>{ 'ids' => ids },
                AccessLevel.USER_MODE
            )) {
                accountByRecord.put(rec.Id, (Id) rec.get('AccountId'));
            }
        }
        Map<String, List<String>> optionsByAccount = new Map<String, List<String>>();
        for (Integer i = 0; i < result.opportunities.size(); i++) {
            ResolvedOpportunity ro = result.opportunities[i];
            Object accountId = ro.values.get('AccountId');
            if (accountId == null) {
                continue;
            }
            for (FieldConfig fc : result.configs) {
                Object v = ro.values.get(fc.apiName);
                if (v instanceof Id && accountByRecord.containsKey((Id) v) && accountByRecord.get((Id) v) != accountId) {
                    String obj = ((Id) v).getSObjectType().getDescribe().getName();
                    String cacheKey = obj + ':' + accountId;
                    if (!optionsByAccount.containsKey(cacheKey)) {
                        List<String> names = new List<String>();
                        Id accountRecordId = (Id) accountId;
                        for (SObject rec : Database.queryWithBinds(
                            'SELECT Name FROM ' + obj + ' WHERE AccountId = :accountRecordId ORDER BY Name LIMIT 5',
                            new Map<String, Object>{ 'accountRecordId' => accountRecordId },
                            AccessLevel.USER_MODE
                        )) {
                            names.add((String) rec.get('Name'));
                        }
                        optionsByAccount.put(cacheKey, names);
                    }
                    result.errors.add(
                        newIssue(
                            i + 1,
                            fc.label,
                            'LOOKUP_ACCOUNT_MISMATCH',
                            fc.label + ' "' + ro.displayValues.get(fc.apiName) + '" is not valid: it must be linked to the account ' +
                                ro.displayValues.get('AccountId') + '. Ask the seller for a ' + fc.label.toLowerCase() + ' from that account.',
                            optionsByAccount.get(cacheKey)
                        )
                    );
                }
            }
        }
    }

    /**
     * An existing opportunity named as the primary driver of a new Deal Group: it must be visible, open, owned by
     * the seller, not in a Deal Group yet and for the same account. It gets the new Deal Group Id on creation.
     */
    private static void resolveExistingPrimary(ValidationResult result) {
        DealGroupMembershipService.Candidate c = result.existingPrimaryCandidate;
        if (c == null) {
            return;
        }
        if (c.opp == null) {
            List<String> options = new List<String>();
            for (Opportunity m : c.matches) {
                options.add(m.Name + (m.Account?.Name != null ? ' - ' + m.Account.Name : ''));
            }
            result.errors.add(
                newIssue(
                    null,
                    'Existing Primary Driver',
                    c.matches.isEmpty() ? 'LOOKUP_NOT_FOUND' : 'AMBIGUOUS_LOOKUP',
                    c.matches.isEmpty()
                        ? 'No existing opportunity found for "' + c.reference + '" that you have access to.'
                        : 'More than one existing opportunity matches "' + c.reference + '". Ask the seller which one they mean.',
                    options
                )
            );
            return;
        }
        Opportunity o = c.opp;
        String link = recordLink(o.Id, o.Name);
        if (String.isNotBlank(result.dealGroupId)) {
            result.errors.add(
                newConflict(
                    'Existing Primary Driver',
                    'EXISTING_PRIMARY_WITH_GROUP',
                    'A deal either joins Deal Group ' + result.dealGroupId + ' or starts a new Deal Group with ' + link +
                        ' as the primary driver, not both.'
                )
            );
        }
        if (String.isNotBlank(o.Deal_Group_Id__c)) {
            result.errors.add(
                newConflict(
                    'Existing Primary Driver',
                    'EXISTING_PRIMARY_GROUPED',
                    link + ' is already in Deal Group ' + o.Deal_Group_Id__c.toUpperCase() +
                        ', so it cannot start a new one. Add the new opportunity to Deal Group ' + o.Deal_Group_Id__c.toUpperCase() + ' instead.'
                )
            );
        }
        if (o.IsClosed) {
            result.errors.add(
                newConflict(
                    'Existing Primary Driver',
                    'EXISTING_PRIMARY_CLOSED',
                    link + ' is already ' + (o.IsWon ? 'Closed Won' : 'Closed Lost') + ', so it cannot be the primary driver of a new Deal Group.'
                )
            );
        }
        if (o.OwnerId != UserInfo.getUserId()) {
            result.errors.add(
                newConflict(
                    'Existing Primary Driver',
                    'EXISTING_PRIMARY_NOT_OWNER',
                    'You are not the owner of ' + link + ' (owner: ' + o.Owner?.Name + '), so it cannot be made the primary driver.'
                )
            );
        }
        for (Integer i = 0; i < result.opportunities.size(); i++) {
            Object accountId = result.opportunities[i].values.get('AccountId');
            if (accountId instanceof Id && accountId != o.AccountId) {
                result.errors.add(
                    newConflict(
                        'Account',
                        'ACCOUNT_MISMATCH',
                        'Opportunity ' + (i + 1) + ' is for ' + result.opportunities[i].displayValues.get('AccountId') + ' but ' + link +
                            ' is for ' + o.Account?.Name + '. All opportunities of a deal must belong to the same DP account.'
                    )
                );
            }
        }
        result.existingPrimary = o;
    }

    private static void checkDealRules(ValidationResult result) {
        Map<String, Integer> nameCounts = new Map<String, Integer>();
        for (ResolvedOpportunity ro : result.opportunities) {
            String name = (String) ro.values.get('Name');
            if (name != null) {
                String key = name.toLowerCase();
                nameCounts.put(key, nameCounts.containsKey(key) ? nameCounts.get(key) + 1 : 1);
            }
        }
        for (String key : nameCounts.keySet()) {
            if (nameCounts.get(key) > 1) {
                result.errors.add(
                    newIssue(
                        null,
                        'Opportunity Name',
                        'DUPLICATE_NAME',
                        'More than one opportunity is named "' + key + '". Each opportunity in the deal needs a distinct name.',
                        null
                    )
                );
            }
        }

        // Same DP account: every opportunity of a deal belongs to one account.
        Id dealAccountId;
        String dealAccountName;
        for (Integer i = 0; i < result.opportunities.size(); i++) {
            ResolvedOpportunity ro = result.opportunities[i];
            if (!(ro.values.get('AccountId') instanceof Id)) {
                continue;
            }
            if (dealAccountId == null) {
                dealAccountId = (Id) ro.values.get('AccountId');
                dealAccountName = ro.displayValues.get('AccountId');
            } else if (ro.values.get('AccountId') != dealAccountId) {
                result.errors.add(
                    newIssue(
                        i + 1,
                        'Account',
                        'ACCOUNT_MISMATCH',
                        'All opportunities of a deal must belong to the same DP account. This opportunity is for ' +
                            ro.displayValues.get('AccountId') + ' but the deal is for ' + dealAccountName + '.',
                        new List<String>{ dealAccountName }
                    )
                );
            }
        }

        Integer existingPrimaries = 0;
        Boolean joiningGroup = String.isNotBlank(result.dealGroupId);
        if (joiningGroup) {
            result.dealGroupId = result.dealGroupId.deleteWhitespace().toUpperCase();
            if (!DEAL_GROUP_FORMAT.matcher(result.dealGroupId).matches()) {
                result.errors.add(
                    newConflict(
                        'Deal Group Id',
                        'INVALID_DEAL_GROUP_ID',
                        result.dealGroupId + ' is not a valid Deal Group Id (expected DG-XXXXX). Give another Deal Group, create a new separate one, or stop.'
                    )
                );
                return;
            }
            List<Opportunity> members = new SystemQueries().dealGroupMembers(new Set<String>{ result.dealGroupId });
            if (members.isEmpty()) {
                // A missing Deal Group is a plan problem, not a field value to fix: it is reported as a conflict.
                result.errors.add(
                    newConflict(
                        'Deal Group Id',
                        'DEAL_GROUP_NOT_FOUND',
                        'Deal Group ' + result.dealGroupId + ' does not exist. Give another Deal Group, create a new separate one, or stop.'
                    )
                );
                return;
            }
            // A group may hold Closed Lost opportunities and opportunities of other owners. It is frozen once any member is Closed Won.
            GroupState state = new GroupState(result.dealGroupId, members);
            state.hasClosedWon = new SystemQueries().groupsWithClosedWon(new Set<String>{ result.dealGroupId })
                .contains(result.dealGroupId);
            existingPrimaries = state.primaryCount;
            if (!state.isActive()) {
                result.errors.add(
                    newConflict(
                        'Deal Group Id',
                        'DEAL_GROUP_INACTIVE',
                        'Deal Group ' + result.dealGroupId + ' is not active because it has a Closed Won opportunity, ' +
                            'so no opportunity can be added to it. Choose another Deal Group or create a new separate one.'
                    )
                );
            }
            if (existingPrimaries > 1) {
                result.errors.add(
                    newConflict(
                        'Primary Driver',
                        'GROUP_HAS_MULTIPLE_PRIMARY',
                        'Deal Group ' + result.dealGroupId + ' already has ' + existingPrimaries +
                            ' primary drivers. It must be fixed before new opportunities can be added to it.'
                    )
                );
            }
            DealGroupMembershipService.DealGroup visible = DealGroupMembershipService.loadGroups(new Set<String>{ result.dealGroupId })
                .get(result.dealGroupId);
            List<String> note = new List<String>();
            if (visible != null && String.isNotBlank(visible.accountName())) {
                note.add('DP Account: ' + visible.accountName());
            }
            if (visible != null && visible.primary != null) {
                note.add('Primary Driver: ' + visible.primary.Name + ' (kept)');
            } else if (existingPrimaries > 0) {
                note.add('Primary Driver: not visible to you (kept)');
            } else {
                note.add('Primary Driver: none yet');
            }
            result.joiningGroupNote = String.join(note, ' | ');
            if (state.accountId != null && dealAccountId != null && state.accountId != dealAccountId) {
                result.errors.add(
                    newConflict(
                        'Account',
                        'ACCOUNT_MISMATCH',
                        'Deal Group ' + result.dealGroupId + ' belongs to a different account than ' + dealAccountName +
                            '. An opportunity can only join a Deal Group of its own account.'
                    )
                );
            }

            // Before the preview, align the new opportunities with the group's primary driver:
            // keep an existing primary driver, or make the first new opportunity the primary driver when there is none.
            if (result.autoAssignPrimary && !result.opportunities.isEmpty()) {
                if (existingPrimaries > 0) {
                    for (ResolvedOpportunity ro : result.opportunities) {
                        ro.isPrimary = false;
                    }
                    result.sharedSourceIndex = 0;
                } else {
                    for (Integer i = 0; i < result.opportunities.size(); i++) {
                        result.opportunities[i].isPrimary = i == 0;
                    }
                    result.sharedSourceIndex = 0;
                    result.primaryAssignedToNew = true;
                }
            } else if (existingPrimaries == 0 && !result.opportunities.isEmpty() && result.opportunities[0].isPrimary) {
                result.primaryAssignedToNew = true;
            }
        }

        Integer primaryCount = result.existingPrimaryReference != null ? 1 : 0;
        for (ResolvedOpportunity ro : result.opportunities) {
            if (ro.isPrimary) {
                primaryCount++;
            }
        }
        Integer totalPrimaries = existingPrimaries + primaryCount;
        if (totalPrimaries == 0) {
            result.errors.add(
                newIssue(
                    null,
                    'Primary Driver',
                    'PRIMARY_REQUIRED',
                    'No opportunity is marked as the primary driver. The first new opportunity should be the primary driver.',
                    null
                )
            );
        } else if (totalPrimaries > 1 && existingPrimaries <= 1) {
            String why = existingPrimaries > 0
                ? 'Deal Group ' + result.dealGroupId + ' already has a primary driver, so a new opportunity cannot also be a primary driver. ' +
                    'The deal details changed since the preview: validate again and show a new preview.'
                : 'Only one opportunity can be the primary driver, but ' + primaryCount + ' are marked.';
            result.errors.add(
                existingPrimaries > 0
                    ? newConflict('Primary Driver', 'MULTIPLE_PRIMARY', why)
                    : newIssue(null, 'Primary Driver', 'MULTIPLE_PRIMARY', why, null)
            );
        }
    }

    // ---------------------------------------------------------------- create

    public static CreateResult createDeal(String payloadJson) {
        CreateResult cr = new CreateResult();
        // Re-validate the confirmed payload exactly as it is: primary flags are never changed at this point.
        cr.validation = validate(payloadJson, false);
        if (!cr.validation.isValid) {
            cr.errorMessage = 'Validation failed. Nothing was created.';
            return cr;
        }
        if (!cr.validation.duplicates.isEmpty()) {
            cr.errorMessage = 'Potential duplicates have not been reviewed by the seller. Nothing was created.';
            return cr;
        }

        Id recordTypeId;
        try {
            recordTypeId = standardRecordTypeId();
        } catch (DealOpportunityException e) {
            cr.errorMessage = e.getMessage() + ' Nothing was created.';
            return cr;
        }
        cr.dealGroupId = String.isNotBlank(cr.validation.dealGroupId) ? cr.validation.dealGroupId : generateDealGroupId();
        List<Opportunity> opps = new List<Opportunity>();
        for (ResolvedOpportunity ro : cr.validation.opportunities) {
            Opportunity opp = new Opportunity(
                Deal_Group_Id__c = cr.dealGroupId,
                Is_Primary_Driver__c = ro.isPrimary,
                RecordTypeId = recordTypeId
            );
            for (String field : ro.values.keySet()) {
                opp.put(field, ro.values.get(field));
            }
            if (opp.StageName == null) {
                opp.StageName = platformStage();
            }
            opps.add(opp);
        }

        Savepoint sp = Database.setSavepoint();
        try {
            Database.insert(opps, true, AccessLevel.USER_MODE);
            if (cr.validation.existingPrimary != null) {
                // The existing opportunity starts the Deal Group: same Id, and it is the primary driver.
                cr.existingPrimary = new Opportunity(
                    Id = cr.validation.existingPrimary.Id,
                    Name = cr.validation.existingPrimary.Name,
                    Deal_Group_Id__c = cr.dealGroupId,
                    Is_Primary_Driver__c = true
                );
                Database.update(
                    new Opportunity(Id = cr.existingPrimary.Id, Deal_Group_Id__c = cr.dealGroupId, Is_Primary_Driver__c = true),
                    true,
                    AccessLevel.USER_MODE
                );
            }
        } catch (Exception e) {
            Database.rollback(sp);
            cr.existingPrimary = null;
            cr.errorMessage = 'Salesforce rejected the opportunities, so none were created: ' + e.getMessage();
            return cr;
        }
        cr.created = opps;
        cr.success = true;
        return cr;
    }

    /** Every opportunity the agent creates uses the Opportunity record type named Standard. */
    @TestVisible
    private static Id standardRecordTypeId() {
        for (Schema.RecordTypeInfo info : Schema.SObjectType.Opportunity.getRecordTypeInfos()) {
            if (info.isMaster()) {
                continue;
            }
            if (info.getDeveloperName() == STANDARD_RECORD_TYPE || info.getName() == STANDARD_RECORD_TYPE) {
                if (!info.isActive() || !info.isAvailable()) {
                    throw new DealOpportunityException(
                        'The Opportunity record type "' + STANDARD_RECORD_TYPE + '" is not active or not assigned to you. Ask your administrator to assign it.'
                    );
                }
                return info.getRecordTypeId();
            }
        }
        throw new DealOpportunityException('The Opportunity record type "' + STANDARD_RECORD_TYPE + '" does not exist in this org.');
    }

    /** Salesforce requires a Stage; when none is configured or given, use the first active value of the org's own picklist. */
    private static String platformStage() {
        for (Schema.PicklistEntry pe : Opportunity.StageName.getDescribe().getPicklistValues()) {
            if (pe.isActive()) {
                return pe.getValue();
            }
        }
        throw new DealOpportunityException('The Opportunity Stage picklist has no active values.');
    }

    /** Markdown link that opens the record in Salesforce, so the seller never has to deal with raw Ids. */
    public static String recordLink(Id recordId, String label) {
        String name = String.isBlank(label) ? String.valueOf(recordId) : label.replace('[', '(').replace(']', ')');
        return '[' + name + '](' + URL.getOrgDomainUrl().toExternalForm() + '/lightning/r/' +
            recordId.getSObjectType().getDescribe().getName() + '/' + recordId + '/view)';
    }

    /**
     * Returns the next Deal Group Id: the highest numeric DG-<number> in the org plus one (DG-10000 when there is
     * none). Read org-wide regardless of the running user's sharing. Ids that are not purely numeric are ignored.
     */
    public static String generateDealGroupId() {
        SystemQueries queries = new SystemQueries();
        Long next = Math.max(queries.maxDealGroupNumber() + 1, FIRST_DEAL_GROUP_NUMBER);
        // Another seller may have just taken the number: check the next few in one query and take the first free one.
        List<String> candidates = new List<String>();
        for (Integer attempt = 0; attempt < 5; attempt++) {
            candidates.add(DEAL_GROUP_PREFIX + String.valueOf(next + attempt));
        }
        Set<String> taken = queries.existingDealGroupIds(new Set<String>(candidates));
        for (String candidate : candidates) {
            if (!taken.contains(candidate)) {
                return candidate;
            }
        }
        throw new DealOpportunityException('Unable to generate a unique Deal Group Id.');
    }

    // ---------------------------------------------------------------- existing deal groups

    /**
     * Finds the account the seller means and its Deal Group opportunities (open and closed ones the seller can see,
     * so the activity status of each group is visible). The value may be an Account Id, the CMAT ID (any account
     * level) or a name (Site accounts only, as before).
     */
    public static ExistingDealGroupResult findExistingDealGroups(String accountIdOrName) {
        ExistingDealGroupResult result = new ExistingDealGroupResult();
        String value = accountIdOrName == null ? '' : accountIdOrName.trim();
        Id accountId = toId(value, Account.SObjectType);
        List<Account> accounts;
        if (accountId != null) {
            accounts = [SELECT Id, Name, CMAT_ID__c, BillingCity, BillingCountry, Type, Owner.Name FROM Account WHERE Id = :accountId AND Account_Level__c='Site' WITH USER_MODE];
        } else {
            String cleaned = cleanName(value);
            accounts = new List<Account>();
            // 1) CMAT ID: exact, case-insensitive, unique, and it matches accounts of any level.
            if (String.isNotBlank(cleaned)) {
                accounts = [
                    SELECT Id, Name, CMAT_ID__c, BillingCity, BillingCountry, Type, Owner.Name
                    FROM Account
                    WHERE CMAT_ID__c = :cleaned
                    WITH USER_MODE
                    LIMIT 2
                ];
            }
            // 2) Otherwise a partial, case-insensitive name match on Site accounts. An exact name match wins when the partial match is ambiguous.
            if (accounts.isEmpty()) {
                String pattern = '%' + cleaned.replace('\\', '\\\\').replace('%', '\\%').replace('_', '\\_') + '%';
                accounts = [
                    SELECT Id, Name, CMAT_ID__c, BillingCity, BillingCountry, Type, Owner.Name
                    FROM Account
                    WHERE Name LIKE :pattern AND Account_Level__c='Site'
                    WITH USER_MODE
                    ORDER BY Name
                    LIMIT 10
                ];
                if (accounts.size() > 1) {
                    List<Account> exact = new List<Account>();
                    for (Account a : accounts) {
                        if (a.Name.equalsIgnoreCase(value) || a.Name.equalsIgnoreCase(cleaned)) {
                            exact.add(a);
                        }
                    }
                    if (exact.size() == 1) {
                        accounts = exact;
                    }
                }
            }
        }
        if (accounts.size() != 1) {
            result.accountCandidates = accounts;
            return result;
        }
        result.account = accounts[0];
        Id matchedAccountId = result.account.Id;
        List<Opportunity> groupedOpps = [
            SELECT Id, Name, StageName, CloseDate, Amount, IsClosed, IsWon, Deal_Group_Id__c, Is_Primary_Driver__c, OwnerId, Owner.Name
            FROM Opportunity
            WHERE AccountId = :matchedAccountId AND Deal_Group_Id__c != NULL
            WITH USER_MODE
            ORDER BY Deal_Group_Id__c, IsClosed, Is_Primary_Driver__c DESC, Name
            LIMIT 200
        ];
        for (Opportunity opp : groupedOpps) {
            String key = opp.Deal_Group_Id__c.toUpperCase();
            if (!result.oppsByDealGroup.containsKey(key)) {
                result.oppsByDealGroup.put(key, new List<Opportunity>());
            }
            result.oppsByDealGroup.get(key).add(opp);
        }
        if (!result.oppsByDealGroup.isEmpty()) {
            for (GroupState gs : groupStates(result.oppsByDealGroup.keySet()).values()) {
                if (!gs.isActive()) {
                    result.inactiveDealGroupIds.add(gs.dealGroupId);
                }
            }
        }
        return result;
    }

    /**
     * One line per account that tells same or similar names apart: location, type, CMAT ID, owner, open opportunities
     * and Deal Groups, with the account as a record link.
     */
    public static List<String> describeAccounts(List<Account> accounts) {
        Set<Id> ids = new Map<Id, Account>(accounts).keySet();
        Map<Id, Integer> openCounts = new Map<Id, Integer>();
        Map<Id, Set<String>> groupsByAccount = new Map<Id, Set<String>>();
        for (Opportunity o : [
            SELECT AccountId, Deal_Group_Id__c
            FROM Opportunity
            WHERE AccountId IN :ids AND IsClosed = FALSE
            WITH USER_MODE
            LIMIT 2000
        ]) {
            openCounts.put(o.AccountId, (openCounts.containsKey(o.AccountId) ? openCounts.get(o.AccountId) : 0) + 1);
            if (String.isNotBlank(o.Deal_Group_Id__c)) {
                if (!groupsByAccount.containsKey(o.AccountId)) {
                    groupsByAccount.put(o.AccountId, new Set<String>());
                }
                groupsByAccount.get(o.AccountId).add(o.Deal_Group_Id__c.toUpperCase());
            }
        }
        List<String> lines = new List<String>();
        for (Account a : accounts) {
            List<String> parts = new List<String>{ recordLink(a.Id, a.Name) };
            List<String> place = new List<String>();
            for (String p : new List<String>{ a.BillingCity, a.BillingCountry }) {
                if (String.isNotBlank(p)) {
                    place.add(p);
                }
            }
            if (!place.isEmpty()) {
                parts.add('Location: ' + String.join(place, ', '));
            }
            if (String.isNotBlank(a.Type)) {
                parts.add('Type: ' + a.Type);
            }
            if (String.isNotBlank(a.CMAT_ID__c)) {
                parts.add('CMAT ID: ' + a.CMAT_ID__c);
            }
            if (a.Owner?.Name != null) {
                parts.add('Account Owner: ' + a.Owner.Name);
            }
            Integer open = openCounts.containsKey(a.Id) ? openCounts.get(a.Id) : 0;
            parts.add(open + ' open ' + (open == 1 ? 'opportunity' : 'opportunities'));
            Set<String> dgs = groupsByAccount.get(a.Id);
            parts.add(dgs == null ? 'no Deal Groups' : 'Deal Groups: ' + String.join(new List<String>(dgs), ', '));
            lines.add(String.join(parts, ' | '));
        }
        return lines;
    }

    // ---------------------------------------------------------------- deal group state

    /**
     * Integrity view of a Deal Group across all of its members, including ones the seller cannot see.
     * Only Ids, the primary flag and the account are read, never names or values.
     */
    public class GroupState {
        public String dealGroupId;
        public Integer memberCount = 0;
        public Integer primaryCount = 0;
        public Id primaryId;
        public Id accountId;
        public Set<Id> memberIds = new Set<Id>();
        public Boolean hasClosedWon = false; // filled by groupStates / checkDealRules, read org-wide

        public GroupState(String dealGroupId, List<Opportunity> members) {
            this.dealGroupId = dealGroupId;
            for (Opportunity m : members) {
                if (m.Deal_Group_Id__c != null && !m.Deal_Group_Id__c.equalsIgnoreCase(dealGroupId)) {
                    continue;
                }
                memberCount++;
                memberIds.add(m.Id);
                if (accountId == null) {
                    accountId = m.AccountId;
                }
                if (m.Is_Primary_Driver__c) {
                    primaryCount++;
                    primaryId = m.Id;
                    accountId = m.AccountId;
                }
            }
        }

        public Boolean exists() {
            return memberCount > 0;
        }

        /** A Deal Group is active while none of its opportunities is Closed Won. */
        public Boolean isActive() {
            return !hasClosedWon;
        }

        public Boolean hasPrimaryDriver() {
            return primaryCount > 0;
        }
    }

    /** Group state for each Deal Group Id, read org-wide. */
    public static Map<String, GroupState> groupStates(Set<String> dealGroupIds) {
        Map<String, List<Opportunity>> byGroup = new Map<String, List<Opportunity>>();
        for (String dg : dealGroupIds) {
            byGroup.put(dg.toUpperCase(), new List<Opportunity>());
        }
        for (Opportunity m : new SystemQueries().dealGroupMembers(byGroup.keySet())) {
            String key = m.Deal_Group_Id__c.toUpperCase();
            if (byGroup.containsKey(key)) {
                byGroup.get(key).add(m);
            }
        }
        Set<String> closedWonGroups = new SystemQueries().groupsWithClosedWon(byGroup.keySet());
        Map<String, GroupState> states = new Map<String, GroupState>();
        for (String dg : byGroup.keySet()) {
            GroupState gs = new GroupState(dg, byGroup.get(dg));
            gs.hasClosedWon = closedWonGroups.contains(dg);
            states.put(dg, gs);
        }
        return states;
    }

    // ---------------------------------------------------------------- potential duplicates

    /**
     * Flags existing open opportunities that may be the same customer deal as a new one. A match needs the
     * same DP account and a close date within DUPLICATE_CLOSE_DATE_WINDOW_DAYS, plus the same primary contact
     * or similar deal context (shared words in the name or description).
     */
    private static void findPotentialDuplicates(ValidationResult result) {
        Set<Id> accountIds = new Set<Id>();
        for (ResolvedOpportunity ro : result.opportunities) {
            if (ro.values.get('AccountId') instanceof Id) {
                accountIds.add((Id) ro.values.get('AccountId'));
            }
        }
        Date earliest;
        Date latest;
        Set<String> newNames = new Set<String>();
        for (ResolvedOpportunity ro : result.opportunities) {
            if (ro.values.get('CloseDate') instanceof Date) {
                Date d = (Date) ro.values.get('CloseDate');
                earliest = earliest == null || d < earliest ? d : earliest;
                latest = latest == null || d > latest ? d : latest;
            }
            if (ro.values.get('Name') instanceof String) {
                newNames.add((String) ro.values.get('Name'));
            }
        }
        if (accountIds.isEmpty() || earliest == null) {
            return;
        }
        // The close date window is applied in the query, so a large account cannot push real matches out of the row limit.
        Date windowStart = earliest.addDays(-DUPLICATE_CLOSE_DATE_WINDOW_DAYS);
        Date windowEnd = latest.addDays(DUPLICATE_CLOSE_DATE_WINDOW_DAYS);
        Map<Id, Opportunity> candidateById = new Map<Id, Opportunity>([
            SELECT Id, Name, Description, AccountId, Account.Name, Primary_Contact__c, CloseDate, Deal_Group_Id__c, Owner.Name
            FROM Opportunity
            WHERE AccountId IN :accountIds AND IsClosed = FALSE AND CloseDate >= :windowStart AND CloseDate <= :windowEnd
            WITH USER_MODE
            ORDER BY CloseDate
            LIMIT 500
        ]);
        // An open opportunity with the very same name on the account is the same deal whatever its close date.
        candidateById.putAll([
            SELECT Id, Name, Description, AccountId, Account.Name, Primary_Contact__c, CloseDate, Deal_Group_Id__c, Owner.Name
            FROM Opportunity
            WHERE AccountId IN :accountIds AND IsClosed = FALSE AND Name IN :newNames
            WITH USER_MODE
            LIMIT 50
        ]);
        List<Opportunity> candidates = candidateById.values();
        String joiningGroup = String.isBlank(result.dealGroupId) ? null : result.dealGroupId.trim().toUpperCase();

        for (Integer i = 0; i < result.opportunities.size(); i++) {
            ResolvedOpportunity ro = result.opportunities[i];
            if (!(ro.values.get('AccountId') instanceof Id)) {
                continue;
            }
            Id accountId = (Id) ro.values.get('AccountId');
            String accountName = ro.displayValues.get('AccountId');
            Set<String> accountWords = significantWords(accountName).keySet();
            String newName = (String) ro.values.get('Name');
            Map<String, String> newWords = significantWords(textOf(newName, ro.values.get('Description')));
            newWords.keySet().removeAll(accountWords);
            Date newClose = ro.values.get('CloseDate') instanceof Date ? (Date) ro.values.get('CloseDate') : null;
            Id newContact = ro.values.get('Primary_Contact__c') instanceof Id ? (Id) ro.values.get('Primary_Contact__c') : null;
            if (newClose == null) {
                continue;
            }

            List<DuplicateMatch> matches = new List<DuplicateMatch>();
            for (Opportunity existing : candidates) {
                if (
                    existing.AccountId != accountId ||
                    result.reviewedDuplicateIds.contains(existing.Id) ||
                    existing.Id == result.existingPrimary?.Id ||
                    (joiningGroup != null && joiningGroup.equalsIgnoreCase(existing.Deal_Group_Id__c))
                ) {
                    continue;
                }
                Boolean sameName = newName != null && newName.equalsIgnoreCase(existing.Name);
                if (existing.CloseDate == null && !sameName) {
                    continue;
                }
                Integer days = existing.CloseDate == null ? null : Math.abs(newClose.daysBetween(existing.CloseDate));
                if (!sameName && days > DUPLICATE_CLOSE_DATE_WINDOW_DAYS) {
                    continue;
                }
                DuplicateMatch dm = new DuplicateMatch();
                dm.opportunityNumber = i + 1;
                dm.newName = newName;
                dm.existing = existing;
                dm.reasons.add('is for the same DP account (' + accountName + ')');
                if (sameName) {
                    dm.reasons.add('has the same name');
                    dm.score += 5;
                }

                Boolean sameContact = newContact != null && existing.Primary_Contact__c == newContact;
                if (sameContact) {
                    dm.reasons.add('has the same primary contact (' + ro.displayValues.get('Primary_Contact__c') + ')');
                    dm.score += 2;
                }

                Map<String, String> existingWords = significantWords(textOf(existing.Name, existing.Description));
                existingWords.keySet().removeAll(accountWords);
                List<String> shared = new List<String>();
                for (String word : existingWords.keySet()) {
                    if (newWords.containsKey(word)) {
                        shared.add(existingWords.get(word));
                    }
                }
                Integer smaller = Math.min(newWords.size(), existingWords.size());
                Boolean similarContext = !shared.isEmpty() && smaller > 0 && shared.size() * 2 >= smaller;
                if (similarContext) {
                    dm.reasons.add('includes ' + String.join(shared, ', ') + ' in its name or description');
                    dm.score += 2 * Decimal.valueOf(shared.size()) / smaller;
                }

                if (!sameName && !sameContact && !similarContext) {
                    continue;
                }
                if (days != null && days <= DUPLICATE_CLOSE_DATE_WINDOW_DAYS) {
                    dm.reasons.add(
                        days == 0
                            ? 'has the same close date (' + String.valueOf(existing.CloseDate) + ')'
                            : 'has a close date within ' + days + ' days (' + String.valueOf(existing.CloseDate) + ')'
                    );
                    dm.score += 1 - Decimal.valueOf(days) / (DUPLICATE_CLOSE_DATE_WINDOW_DAYS + 1);
                }
                if (String.isNotBlank(existing.Deal_Group_Id__c)) {
                    dm.reasons.add('is already in Deal Group ' + existing.Deal_Group_Id__c);
                }
                matches.add(dm);
            }
            matches.sort();
            for (Integer m = 0; m < matches.size(); m++) {
                // Only the strongest matches are shown, but continuing reviews them all so no second round appears.
                result.matchedDuplicateIds.add(matches[m].existing.Id);
                if (m < MAX_DUPLICATES_PER_OPPORTUNITY) {
                    result.duplicates.add(matches[m]);
                }
            }
        }
    }

    /** Lower-case word to original word, without stop words and short tokens. */
    @TestVisible
    private static Map<String, String> significantWords(String text) {
        Map<String, String> words = new Map<String, String>();
        if (String.isBlank(text)) {
            return words;
        }
        for (String raw : text.split('[^A-Za-z0-9]+')) {
            String key = raw.toLowerCase();
            if (key.length() >= 2 && !STOP_WORDS.contains(key) && !key.isNumeric() && !words.containsKey(key)) {
                words.put(key, raw);
            }
        }
        return words;
    }

    private static String textOf(Object first, Object second) {
        return (first == null ? '' : String.valueOf(first)) + ' ' + (second == null ? '' : String.valueOf(second));
    }

    /** "a, b and c" */
    public static String joinReasons(List<String> reasons) {
        if (reasons.size() <= 1) {
            return reasons.isEmpty() ? '' : reasons[0];
        }
        List<String> head = new List<String>();
        for (Integer i = 0; i < reasons.size() - 1; i++) {
            head.add(reasons[i]);
        }
        return String.join(head, ', ') + ' and ' + reasons[reasons.size() - 1];
    }

    /** Org-wide reads needed for Deal Group Id uniqueness and Deal Group integrity rules. */
    private without sharing class SystemQueries {
        Set<String> existingDealGroupIds(Set<String> ids) {
            Set<String> taken = new Set<String>();
            List<Opportunity> used = [SELECT Deal_Group_Id__c FROM Opportunity WHERE Deal_Group_Id__c IN :ids];
            for (Opportunity opp : used) {
                taken.add(opp.Deal_Group_Id__c);
            }
            return taken;
        }

        /** Highest numeric part of any DG-<digits> Id, or 0. Text sorts by character, so each digit count is read on its own. */
        Long maxDealGroupNumber() {
            for (Integer digits = MAX_DEAL_GROUP_DIGITS; digits >= 1; digits--) {
                String shape = DEAL_GROUP_PREFIX + '_'.repeat(digits);
                // Digits sort before letters, so Ids starting with a digit sit between 'DG-0' and 'DG-A'; this keeps out DG-QA001 style Ids.
                List<Opportunity> top = [
                    SELECT Deal_Group_Id__c
                    FROM Opportunity
                    WHERE Deal_Group_Id__c LIKE :shape AND Deal_Group_Id__c >= 'DG-0' AND Deal_Group_Id__c < 'DG-A'
                    ORDER BY Deal_Group_Id__c DESC
                    LIMIT 20
                ];
                Long best = 0;
                for (Opportunity o : top) {
                    String digitsPart = o.Deal_Group_Id__c.substring(DEAL_GROUP_PREFIX.length());
                    if (digitsPart.isNumeric()) {
                        best = Math.max(best, Long.valueOf(digitsPart));
                    }
                }
                if (best > 0) {
                    return best;
                }
            }
            return 0;
        }

        /** Deal Groups (upper case) that contain at least one Closed Won opportunity, read org-wide. */
        Set<String> groupsWithClosedWon(Set<String> dealGroupIds) {
            Set<String> result = new Set<String>();
            if (dealGroupIds.isEmpty()) {
                return result;
            }
            for (AggregateResult ar : [
                SELECT Deal_Group_Id__c dg
                FROM Opportunity
                WHERE Deal_Group_Id__c IN :dealGroupIds AND IsWon = TRUE
                GROUP BY Deal_Group_Id__c
            ]) {
                result.add(((String) ar.get('dg')).toUpperCase());
            }
            return result;
        }

        List<Opportunity> dealGroupMembers(Set<String> dealGroupIds) {
            return [
                SELECT Id, Deal_Group_Id__c, Is_Primary_Driver__c, AccountId
                FROM Opportunity
                WHERE Deal_Group_Id__c IN :dealGroupIds
                LIMIT 5000
            ];
        }
    }

    // ---------------------------------------------------------------- helpers

    public static String issuesToText(List<Issue> issues) {
        List<String> lines = new List<String>();
        for (Issue issue : issues) {
            String line = '- ' + (issue.opportunityNumber != null ? 'Opportunity ' + issue.opportunityNumber + ': ' : '') + issue.message;
            if (issue.suggestions != null && !issue.suggestions.isEmpty()) {
                line += ' Options: ' + String.join(issue.suggestions, '; ');
            }
            lines.add(line);
        }
        return String.join(lines, '\n');
    }

    @TestVisible
    private static Date parseDate(String value) {
        Matcher m = DATE_TOKEN.matcher(value.trim());
        if (m.matches()) {
            Date d = Date.today();
            if (m.group(1) == null) {
                return d;
            }
            Integer amount = Integer.valueOf(m.group(2)) * (m.group(1) == '-' ? -1 : 1);
            switch on m.group(3).toUpperCase() {
                when 'D' {
                    return d.addDays(amount);
                }
                when 'W' {
                    return d.addDays(amount * 7);
                }
                when 'M' {
                    return d.addMonths(amount);
                }
                when else {
                    return d.addYears(amount);
                }
            }
        }
        try {
            return Date.valueOf(value.length() > 10 ? value.substring(0, 10) : value);
        } catch (Exception e) {
            return null;
        }
    }

    private static void put(ResolvedOpportunity ro, FieldConfig fc, Object value, String display) {
        ro.values.put(fc.apiName, value);
        ro.displayValues.put(fc.apiName, display);
    }

    private static Issue newConflict(String field, String code, String message) {
        Issue issue = newIssue(null, field, code, message, null);
        issue.isConflict = true;
        return issue;
    }

    private static Issue newIssue(Integer oppNumber, String field, String code, String message, List<String> suggestions) {
        Issue issue = new Issue();
        issue.opportunityNumber = oppNumber;
        issue.field = field;
        issue.code = code;
        issue.message = message;
        issue.suggestions = suggestions;
        return issue;
    }

    /** A name as typed in chat: without surrounding quotes and trailing sentence punctuation ("QA Agent Test Co." -> "QA Agent Test Co"). */
    @TestVisible
    private static String cleanName(String value) {
        String result = value == null ? '' : value.trim();
        Matcher m = NAME_NOISE.matcher(result);
        return m.matches() ? m.group(1).trim() : result;
    }

    public static Id toId(String value, Schema.SObjectType expected) {
        if (String.isBlank(value) || (value.length() != 15 && value.length() != 18)) {
            return null;
        }
        try {
            Id candidate = Id.valueOf(value);
            return candidate.getSObjectType() == expected ? candidate : null;
        } catch (Exception e) {
            return null;
        }
    }

    private static Map<String, Object> asMap(Object value) {
        return value instanceof Map<String, Object> ? (Map<String, Object>) value : new Map<String, Object>();
    }

    public static String asString(Object value) {
        if (value == null) {
            return null;
        }
        String s = String.valueOf(value).trim();
        return s.length() == 0 ? null : s;
    }

    private static Boolean toBoolean(Object value) {
        if (value instanceof Boolean) {
            return (Boolean) value;
        }
        String s = value == null ? '' : String.valueOf(value).trim().toLowerCase();
        if (s == 'true' || s == 'yes' || s == 'y') {
            return true;
        }
        if (s == 'false' || s == 'no' || s == 'n') {
            return false;
        }
        return null;
    }
}