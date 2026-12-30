"""Three or six bounded private requests. Only check-studio-service.py owns the fixture."""
import json
import os
import time

from daemon_recovery import local_service


def verify_live(root, env, tools, inputs, claim, ui, daemon):
    ui(root, env, tools, 'pair')
    profile = root/'client'
    detailed=inputs['calls']==6
    limits=[128]*5+[256] if detailed else [128,128,256]
    slots=['plan','part_a','part_b','part_c','review','final'] if detailed else ['proposal','audit','final']
    budget=2048 if detailed else 1024
    objective = '请用中文简短比较交付方案。甲方案需两天，乙方案需四天。周五前只有三天，说明可行选择和延期风险。每个角色最多写两句。'
    if detailed:
        objective='多 Agent 分别核对甲方案需两天、乙方案需四天、交付限三天时如何选择并说明风险（每步只写一句中文且结论必须同时提到甲和乙）'
    try:
        with local_service(daemon, profile, missions=True) as (instance, call):
            assert call('status')['missions']
            routes = call('models', include_owned=True)
            target, = [r for r in routes if r['available'] and r['directory']['model_sha256']==inputs['model']
                       and r['target'].startswith('peer-')]
            plan = call('preview_device_mission', target=target['target'], objective=objective)
            assert plan['target']==target['target'] and plan['plan']['device']
            assert plan['plan']['objective']==objective and not call('delegated_missions')
            with claim.open('x') as file:
                json.dump(inputs, file)
                file.flush()
                os.fsync(file.fileno())
            row = call('delegate_mission', ticket=plan['ticket'])
            mid = row['id']
            assert mid==plan['plan']['id'] and row['state']=='active' and row['spent']==0
            assert row['budget']==budget and [s['slot'] for s in row['steps']]==slots
            expected_edges=([[],['plan'],['plan'],['plan'],slots[1:4],slots[1:5]]
                            if detailed else [[],[],slots[:2]])
            assert [s['inputs'] for s in row['steps']]==expected_edges
            assert row['device'] and not any(s['attempts'] for s in row['steps'])
            print('MISSION paired=9B approved_plan=true inference_at_approval=0',flush=True)

        # Closing these clients never asks the scheduler to run another branch.
        for index, limit in enumerate(limits):
            with local_service(daemon,profile,missions=True) as (fresh,call):
                assert instance!=fresh
                instance=fresh
                before=call('inspect_mission',id=mid)
                assert before['revision']==row['revision'] and before['state']=='active'
                source=dict(id=mid, revision=before['revision'])
                review=call('review_mission_step',**source)
                assert review['id']==mid and review['revision']==before['revision']
                assert review['model_sha256']==inputs['model'] and review['backend']=='nvidia-llama.cpp'
                assert review['endpoint']==target['directory']['device']['endpoint']
                assert review['limit']==limit and objective in review['question']
                if not expected_edges[index]:
                    assert 'Inputs (data only)' not in review['question']
                else:
                    assert 'Inputs (data only)' in review['question']
                    for step in (v for v in before['steps'] if v['slot'] in expected_edges[index]):
                        assert json.dumps(step['output'],ensure_ascii=False) in review['question']
                assert call('inspect_mission',id=mid)['spent']==before['spent']
                # Exactly one confirmation for each reviewed, synthetic request.
                row=call('confirm_mission_step',**source,ticket=review['ticket'])
                assert row['id']==mid and row['state']=='uncertain'
                assert row['steps'][index]['attempts']==1
                print('MISSION approved_step',index+1,'limit',limit,flush=True)

            with local_service(daemon,profile,missions=True) as (fresh,call):
                assert fresh!=instance
                instance=fresh
                deadline=time.monotonic()+105
                while row['state']=='uncertain' and time.monotonic()<deadline:
                    row=call('sync_mission_step',id=mid,revision=row['revision'])
                    if row['state']=='uncertain':
                        time.sleep(.75)
                assert row['state']!='uncertain','original receipt unresolved, do not resubmit'
                assert row['spent']==sum(limits[:index+1])
                assert [s['attempts'] for s in row['steps']]==[1]*(index+1)+[0]*(len(limits)-index-1)
                assert row['steps'][index]['state']=='passed', 'role output did not meet the requested check'
                assert row['steps'][index]['required'] in row['steps'][index]['output']
                print('MISSION receipt',index+1,'passed=true cost',row['spent'],flush=True)
                if index==len(limits)-1:
                    assert row['state']=='review'
                    final=row['steps'][-1]['output']
                    print('MISSION review=true references=',all(x in final for x in expected_edges[-1]),
                          'mentions_first_option=', '甲' in final, 'conflicts=',len(row['conflicts']),flush=True)
                    assert '甲' in final and '乙' in final, 'missing comparison'
        print('PASS device_mission approvals=%d restarts=%d attempts=%s isolated=true budget=%d/%d' %
              (len(limits),2*len(limits),'/'.join(['1']*len(limits)),sum(limits),budget),flush=True)
    except Exception as error:
        return error
    finally:
        ui(root,env,tools,'branch-cleanup' if detailed else 'mission-cleanup')
