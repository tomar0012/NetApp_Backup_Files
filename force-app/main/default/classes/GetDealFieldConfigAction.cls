/**
 * Agent action: returns the Opportunity fields to collect, driven by Deal_Field_Config__mdt.
 */
public with sharing class GetDealFieldConfigAction {
    public class Request {
        @InvocableVariable(
            label='Channel'
            description='Optional. The deal channel (Direct or Indirect) if already known; Indirect adds the indirect-only required fields.'
        )
        public String channel;
    }

    public class Response {
        @InvocableVariable(label='Field Guide' description='Plain-language list of shared fields (ask once) and per-opportunity fields (ask for every opportunity), with valid values and defaults.')
        public String fieldGuide;

        @InvocableVariable(label='Field Config JSON' description='Machine-readable field configuration.')
        public String fieldConfigJson;

        @InvocableVariable(label='Default Values' description='Fields that have a default value, one per line as "- Label: value". Show these to the seller and let them use the defaults or give new values. Empty when no field has a default.')
        public String defaultValues;
    }

    @InvocableMethod(
        label='Get Deal Field Configuration'
        description='Returns the fields required to create multi-deal opportunities: which are shared across the deal group (ask once) and which must be asked for each opportunity, plus valid picklist values and defaults.'
    )
    public static List<Response> getConfig(List<Request> requests) {
        List<Response> responses = new List<Response>();
        for (Request req : requests) {
            List<DealOpportunityService.Issue> warnings = new List<DealOpportunityService.Issue>();
            List<DealOpportunityService.FieldConfig> configs = DealOpportunityService.loadCreateConfig(warnings);
            Boolean indirect = req != null && 'indirect'.equalsIgnoreCase(req.channel == null ? '' : req.channel.trim());

            List<String> shared = new List<String>();
            List<String> perOpp = new List<String>();
            List<String> defaults = new List<String>();
            for (DealOpportunityService.FieldConfig fc : configs) {
                Boolean required = fc.requiredOnCreate || (indirect && fc.requiredForIndirect);
                String line = '- ' + fc.label + ' [' + fc.apiName + ', ' + fc.dataType +
                    (fc.dataType == 'Lookup' && String.isNotBlank(fc.lookupObject) ? ' to ' + fc.lookupObject : '') + '] ' +
                    (required ? 'REQUIRED' : (fc.requiredForIndirect ? 'required only for Indirect channel' : 'optional'));
                if (String.isNotBlank(fc.defaultValue)) {
                    line += '; default: ' + fc.defaultDisplay;
                    defaults.add('- ' + fc.label + ': ' + fc.defaultDisplay);
                }
                if (fc.validValues != null && !fc.validValues.isEmpty()) {
                    line += '; valid values: ' + String.join(fc.validValues, ', ');
                }
                if (String.isNotBlank(fc.promptHint)) {
                    line += '; ' + fc.promptHint;
                }
                (fc.includeInSync ? shared : perOpp).add(line);
            }

            List<String> guide = new List<String>{
                'SHARED FIELDS (Include In Sync = true; collect on the primary driver, then offer to reuse on the next opportunities):'
            };
            guide.addAll(shared.isEmpty() ? new List<String>{ '- none' } : shared);
            guide.add('');
            guide.add('PER-OPPORTUNITY FIELDS (Include In Sync = false; ask for every opportunity, never copy automatically):');
            guide.addAll(perOpp.isEmpty() ? new List<String>{ '- none' } : perOpp);
            if (!indirect) {
                guide.add('');
                guide.add('If the Channel is Indirect, call this action again with channel=Indirect to get the extra required fields.');
            }
            if (!warnings.isEmpty()) {
                guide.add('');
                guide.add('CONFIGURATION NOTES:');
                guide.add(DealOpportunityService.issuesToText(warnings));
            }

            Response res = new Response();
            res.defaultValues = String.join(defaults, '\n');
            res.fieldGuide = String.join(guide, '\n');
            res.fieldConfigJson = JSON.serialize(configs);
            responses.add(res);
        }
        return responses;
    }
}