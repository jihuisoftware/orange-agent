import {useId,useState} from 'react';
import {useQuery} from '@tanstack/react-query';
import {Alert,Button,Form,Input,Spin} from 'antd';
import type {ComputeClient} from '../api/compute-client';
import type {PlacementRegion,Price,TextCapacityQuery,TextPlacement} from '../api/compute-contracts';
import {formatCredits,parseCredits} from '../api/accounts';

export const placementRegions:Record<PlacementRegion,string>={us:'美国',jp:'日本',cn:'中国内地',hk:'中国香港'};
export interface PlacementChoice {price:Price;placement:TextPlacement}

export function TextCapacityPicker({api,scope,models,outputLimit,disabled,selection,onSelect}:{
 api:ComputeClient;scope:string;models:string[];outputLimit:number;disabled:boolean;
 selection?:PlacementChoice;onSelect:(choice?:PlacementChoice)=>void;
}){
 const list=useId();
 const [model,setModel]=useState(''),[region,setRegion]=useState<PlacementRegion|''>(''),[ceiling,setCeiling]=useState(''),[units,setUnits]=useState('128');
 const [requested,setRequested]=useState<TextCapacityQuery>();
 const maximum=parseCredits(ceiling);
 const estimate=/^[1-9][0-9]{0,4}$/.test(units)?Number(units):0;
 const valid=Boolean(region&&/^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$/.test(model)&&maximum!==undefined&&estimate>0&&estimate<=32768&&outputLimit>0&&outputLimit<=4096);
 const current=requested&&requested.output_limit===outputLimit&&requested.model_version===model&&requested.region_id===region&&requested.max_amount===maximum&&requested.estimated_input_units===estimate;
 const offers=useQuery({queryKey:['text-capacity',scope,requested],queryFn:({signal})=>api.textCapacity(requested!,signal),
   enabled:Boolean(current),retry:false,refetchOnWindowFocus:false,refetchOnReconnect:false,gcTime:0});
 function clear(){setRequested(undefined);onSelect();}
 function search(){
   if(!region||maximum===undefined||!valid)return;
   onSelect();
   if(current){void offers.refetch();return;}
   setRequested({region_id:region,model_version:model,max_amount:maximum,estimated_input_units:estimate,output_limit:outputLimit});
 }
 return <fieldset disabled={disabled} className="capacity-picker">
   <legend>按条件查找空闲节点</legend>
   <Form.Item label="指定模型版本"><Input aria-label="指定模型版本" list={list} value={model} maxLength={128}
     onChange={e=>{clear();setModel(e.target.value);}}/><datalist id={list}>{models.map(v=><option key={v} value={v}/>)}</datalist></Form.Item>
   <Form.Item label="执行地区"><select aria-label="执行地区" value={region} onChange={e=>{clear();setRegion(e.target.value as PlacementRegion|'');}}>
     <option value="">选择登记地区</option>{Object.entries(placementRegions).map(([k,v])=><option key={k} value={k}>{v}</option>)}</select></Form.Item>
   <Form.Item label="费用上限（积分）"><Input aria-label="费用上限（积分）" value={ceiling} maxLength={32} inputMode="decimal"
     onChange={e=>{clear();setCeiling(e.target.value);}}/></Form.Item>
   <Form.Item label="预计输入单元" extra="用于比较价格；正式报价按上传后实际计量的输入计算。"><Input aria-label="预计输入单元" value={units} maxLength={5} inputMode="numeric"
     onChange={e=>{clear();setUnits(e.target.value);}}/></Form.Item>
   <Button htmlType="button" disabled={!valid||disabled||offers.isFetching} onClick={search}>查询空闲节点</Button>
   {current&&(offers.isFetching?<Spin aria-label="正在查询空闲节点"/>:offers.isError?<Alert type="warning" title="节点目录暂不可读"/>:
     offers.data?.length?<Form.Item label="符合条件的节点"><select aria-label="符合条件的节点" value={selection?.price.price_version??''}
       onChange={e=>{const entry=offers.data?.find(v=>v.price.price_version===e.target.value);
         onSelect(entry&&requested?{price:entry.price,placement:{region_id:requested.region_id,model_version:requested.model_version,max_amount:requested.max_amount}}:undefined);}}>
       <option value="">选择节点</option>{offers.data.map(x=><option key={x.price.price_version} value={x.price.price_version}>
         {x.price.node_id} · 预计最高 {formatCredits(x.estimated_max_amount)} 积分
       </option>)}</select></Form.Item>:offers.data&&<p role="status">当前没有符合全部条件的空闲节点。</p>)}
 </fieldset>;
}
